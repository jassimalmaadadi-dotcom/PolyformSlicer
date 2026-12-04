import Foundation

/// Project edits only. These values never authorize a printer command or qualify
/// an AMS/nozzle assignment for sending a print.
enum StudioPrinterSyncKind: String, Identifiable {
    case printer, filaments
    var id: String { rawValue }
    var title: String { self == .printer ? "Sync printer information" : "Synchronize filament list from AMS" }
}

struct StudioPrinterSyncSlot: Equatable, Identifiable {
    var amsID: Int
    var trayID: Int
    var physicalExtruderID: Int
    var filamentID: String
    var presetID: String
    var material: String
    var color: String
    var id: String { "\(amsID):\(trayID)" }
    var label: String {
        if (0..<4).contains(amsID), (0..<4).contains(trayID) {
            return "AMS-\(String(UnicodeScalar(65 + amsID)!)) · \(String(UnicodeScalar(65 + amsID)!))\(trayID + 1)"
        }
        return "AMS HT \(amsID - 127)"
    }
    /// Generic project assignment resolved through catalog physicalExtruderMap; nil preserves H2C.
    var logicalExtruderID: Int? = nil
    var logicalExtruder: Int { logicalExtruderID ?? (physicalExtruderID == 1 ? 1 : 2) }
}

struct StudioPrinterSyncInventory: Equatable {
    let kind: StudioPrinterSyncKind
    let binding: StudioH2CObservationBinding
    let model: String
    var nozzles: [StudioPrinterNozzle] = []
    var slots: [StudioPrinterSyncSlot] = []
    /// A reported legacy diameter, never an invented hotend identity, health or flow.
    var legacyNozzleDiameter: Double? = nil
    var legacyNozzleType: String? = nil
}

enum StudioPrinterSyncError: Error, LocalizedError {
    case needsConnection, incomplete(String), stale, changed, unsupportedModel
    case noFilaments, noPrinterPreset, ambiguous(String), incompatible(String)
    var errorDescription: String? {
        switch self {
        case .needsConnection: return "Connect to the printer in Device before syncing."
        case .incomplete(let field): return "The printer hasn't reported its \(field) yet. Refresh and try again."
        case .stale: return "The printer's report is out of date. Refresh before syncing."
        case .changed: return "The printer changed. Refresh this preview before applying."
        case .unsupportedModel: return "The connected printer hasn't reported a supported setup. Choose its presets manually for now."
        case .noFilaments: return "No filaments are loaded in the AMS. Project filaments kept."
        case .noPrinterPreset: return "No matching preset for the connected printer and nozzle size. Choose another available size or printer preset."
        case .ambiguous(let value): return "Several presets match \(value). Choose one for this slot."
        case .incompatible(let value): return value
        }
    }
}

extension StudioH2CObservedInventory {
    /// Unlike print preflight, sync has no artifact, calibration or actuation
    /// requirements. Each domain still has its own original callback receipt.
    func syncInventory(kind: StudioPrinterSyncKind, model: String, now: StudioH2CObservationReceipt) throws -> StudioPrinterSyncInventory {
        guard let binding else { throw StudioPrinterSyncError.needsConnection }
        guard model == "Bambu Lab H2C" else { throw StudioPrinterSyncError.unsupportedModel }
        let extruder = try syncValue(extruders, field: "nozzles", now: now)
        guard case .known(2) = extruder.count, case .known(let ids) = extruder.ids,
              ids.count == 2, Set(ids) == Set([0, 1]) else {
            throw StudioPrinterSyncError.incomplete("H2C extruder identities")
        }
        var result = StudioPrinterSyncInventory(kind: kind, binding: binding, model: model)
        if kind == .printer {
            let domain = try syncValue(nozzles, field: "hotends", now: now)
            guard case .known(let reports) = domain.inventory else { throw StudioPrinterSyncError.incomplete("hotends") }
            var seen = Set<Int>()
            for report in reports {
                guard case .known(let id) = report.id, (id == 0 || id == 1 || (0x10...0x1f).contains(id)),
                      seen.insert(id).inserted,
                      case .known(let diameter) = report.diameter, diameter.isFinite, diameter >= 0,
                      case .known(let type) = report.type else { throw StudioPrinterSyncError.incomplete("hotend identities") }
                // Explicit empty positions do not count as installed nozzles.
                if diameter == 0 && type == "N/A" { continue }
                guard diameter > 0, case .known(let status) = report.status, status >= 0 else {
                    throw StudioPrinterSyncError.incomplete("hotend size and condition")
                }
                result.nozzles.append(.init(id: id, position: nil, location: nil, diameter: diameter,
                    type: type, status: status, filamentID: nil, color: nil, wear: nil))
            }
            result.nozzles.sort { $0.id! < $1.id! }
        } else {
            let domain = try syncValue(ams, field: "AMS", now: now)
            guard case .known(let units) = domain.units, case .known(let unitFlags) = domain.unitPresence,
                  case .known(let trayFlags) = domain.trayPresence else { throw StudioPrinterSyncError.incomplete("AMS and spools") }
            var seenUnits = Set<Int>()
            for unit in units {
                guard case .known(let id) = unit.id, seenUnits.insert(id).inserted,
                      case .known(let type) = unit.typeCode, case .known(let trays) = unit.trays else {
                    throw StudioPrinterSyncError.incomplete("AMS identities")
                }
                var seenTrays = Set<Int>()
                for tray in trays {
                    guard case .known(let trayID) = tray.id, seenTrays.insert(trayID).inserted else { throw StudioPrinterSyncError.incomplete("AMS slot identities") }
                    let bits = try Self.presenceBits(ams: id, tray: trayID, type: type)
                    guard try Self.hexBit(unitFlags, bits.0), try Self.hexBit(trayFlags, bits.1) else { continue }
                    guard case .known(let physical) = unit.bindingCode, [0, 1].contains(physical) else {
                        throw StudioPrinterSyncError.incomplete("AMS nozzle binding")
                    }
                    guard case .known(let color) = tray.color, let normalizedColor = StudioPrinterSync.normalizedColor(color) else {
                        throw StudioPrinterSyncError.incomplete("loaded filament color")
                    }
                    func text(_ value: StudioH2CEvidence<String>) -> String { if case .known(let value) = value { return value }; return "" }
                    result.slots.append(.init(amsID: id, trayID: trayID, physicalExtruderID: physical,
                        filamentID: text(tray.filamentID), presetID: text(tray.presetID), material: text(tray.material), color: normalizedColor))
                }
            }
            result.slots.sort { ($0.amsID, $0.trayID) < ($1.amsID, $1.trayID) }
        }
        return result
    }

    private func syncValue<T: Equatable & Sendable>(_ state: StudioH2CStampedEvidence<T>, field: String, now: StudioH2CObservationReceipt) throws -> T {
        guard case .known(let value) = state.evidence, let receipt = state.receipt else { throw StudioPrinterSyncError.incomplete(field) }
        let ages = [now.receivedAt.timeIntervalSince(receipt.receivedAt), now.receivedUptime - receipt.receivedUptime]
        guard now.receivedAt.timeIntervalSince1970.isFinite, now.receivedUptime.isFinite,
              ages.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 30 }) else { throw StudioPrinterSyncError.stale }
        return value
    }
}

struct StudioPrinterSyncProposal {
    var selection: ProfileSelection
    var colors: [String]?
    var changes: [String]
    var warnings: [String] = []
}

enum StudioPrinterSync {
    static func retainedSelections(previous: StudioPrinterSyncInventory?, current: StudioPrinterSyncInventory,
                                   selected: [String: String], catalog: ProfileCatalogState) -> [String: String] {
        guard let previous, previous.kind == .filaments, current.kind == .filaments,
              previous.binding == current.binding else { return [:] }
        var result: [String: String] = [:]
        for slot in current.slots where previous.slots.contains(slot) {
            if let name = selected[slot.id], catalog.filaments.contains(where: { $0.name == name && $0.compatible }) {
                result[slot.id] = name
            }
        }
        return result
    }

    static func normalizedColor(_ text: String) -> String? {
        let value = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard [6, 8].contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
        return "#" + value.uppercased()
    }

    /// The exact matches for a spool: its setting ID, else its filament ID on a
    /// compatible root preset (desktop get_preset_base: system presets and
    /// unparented user presets). Like desktop sync_ams_list, the reported type
    /// doesn't filter an exact ID match. resolve() adds the fallbacks.
    static func candidates(for slot: StudioPrinterSyncSlot, catalog: ProfileCatalogState) -> [StudioPreset] {
        StudioFilamentMatcher.exact(filamentID: slot.filamentID, presetID: slot.presetID, presets: catalog.filaments)
    }

    /// Only an exact identity or same-type generic preset can be selected
    /// automatically. Unknown spools require a choice in the Sync review.
    static func resolve(_ slot: StudioPrinterSyncSlot, catalog: ProfileCatalogState, current: String? = nil,
                        fallback: Bool = false) -> StudioFilamentMatch<StudioPreset>? {
        let kept = current.flatMap { name in catalog.filaments.first { $0.name == name && $0.compatible } }
        guard let match = StudioFilamentMatcher.resolve(filamentID: slot.filamentID, presetID: slot.presetID, reportedType: slot.material,
                                                        presets: catalog.filaments, current: kept, fallback: fallback),
              match.kind == .exact || match.kind == .generic else { return nil }
        return match
    }

    /// The presets a loaded spool stands for in the project: its exact
    /// matches, else the generic preset for its type. Sidebar badges and the
    /// AMS slot entries in the filament menu use this.
    static func presets(for slot: StudioPrinterSyncSlot, catalog: ProfileCatalogState) -> [StudioPreset] {
        let exact = candidates(for: slot, catalog: catalog)
        if !exact.isEmpty { return exact }
        return resolve(slot, catalog: catalog).map { [$0.preset] } ?? []
    }

    /// The type the printer means for this spool: a known system filament ID
    /// wins over the reported tray_type (desktop setting_id_to_type).
    static func trayType(of slot: StudioPrinterSyncSlot, catalog: ProfileCatalogState) -> String {
        StudioFilamentMatcher.trayType(filamentID: slot.filamentID, reported: slot.material, presets: catalog.filaments)
    }

    static func targetPrinter(inventory: StudioPrinterSyncInventory, diameter: Double, current: ProfileSelection, catalog: ProfileCatalogState) throws -> StudioPreset {
        guard inventory.kind == .printer, diameter.isFinite, diameter > 0 else { throw StudioPrinterSyncError.noPrinterPreset }
        if let selected = catalog.printers.first(where: { $0.name == current.printer }),
           selected.system != true, selected.origin != .project {
            throw StudioPrinterSyncError.incompatible("Custom printer preset: sync won't replace it. Check its nozzles by hand.")
        }
        let matches = catalog.printers.filter { $0.system == true && $0.printerModel == inventory.model &&
            $0.nozzleCount > 0 && $0.nozzleDiameters.count == $0.nozzleCount && $0.nozzleDiameters.allSatisfy { abs($0 - diameter) < 0.0001 } }
        if let retained = matches.first(where: { $0.name == current.printer }) { return retained }
        guard matches.count == 1 else { throw StudioPrinterSyncError.noPrinterPreset }
        return matches[0]
    }

    static func hardware(inventory: StudioPrinterSyncInventory, printer: StudioPreset, current: ProfileSelection,
                         previous: ProfileCatalogState, choices: ProfileCatalogState) throws -> StudioPrinterSyncProposal {
        guard inventory.kind == .printer, printer.printerModel == inventory.model, printer.nozzleCount > 0,
              printer.nozzleCapabilities.count == printer.nozzleCount,
              printer.nozzleDiameters.count == printer.nozzleCount else { throw StudioPrinterSyncError.noPrinterPreset }
        var proposed = current
        proposed.printer = printer.name
        proposed.process = StudioProfileChoice.process(for: printer.name, current: current.process, previous: previous, choices: choices)
        proposed.filaments = StudioProfileChoice.materials(current.filaments, previous: previous, choices: choices)
        var counts = Array(repeating: Dictionary<Int, Int>(), count: printer.nozzleCount)
        var warnings: [String] = []
        if let diameter = inventory.legacyNozzleDiameter {
            guard printer.nozzleCount == 1, printer.nozzleCapabilities[0].maximumCount == 1,
                  abs(diameter - printer.nozzleDiameters[0]) < 0.0001 else { throw StudioPrinterSyncError.noPrinterPreset }
            counts[0][printer.nozzleCapabilities[0].defaultVolumeType] = 1
            warnings.append("Nozzle size comes from the printer report. Flow uses this printer's preset default.")
        }
        for nozzle in inventory.nozzles {
            guard let id = nozzle.id, let diameter = nozzle.diameter else { throw StudioPrinterSyncError.incomplete("hotend identities") }
            guard nozzle.isInfoReliable == true, nozzle.conditionName == "Normal" else {
                warnings.append("Hotend \(id) is not confirmed healthy and is excluded."); continue
            }
            let mapping = printer.physicalExtruderMap.isEmpty && inventory.model == "Bambu Lab H2C" ? [1, 0] : printer.physicalExtruderMap
            // Only H2C's source-backed rack serves physical extruder 0.
            let physical = inventory.model == "Bambu Lab H2C" && (0x10...0x1f).contains(id) ? 0 : id
            guard let logical = mapping.firstIndex(of: physical), printer.nozzleDiameters.indices.contains(logical) else {
                throw StudioPrinterSyncError.incomplete("physical nozzle assignments")
            }
            guard abs(diameter - printer.nozzleDiameters[logical]) < 0.0001 else { continue }
            let values: [String: Int] = ["Standard": 0, "High Flow": 1, "TPU High Flow": 3, "E3D High Flow": 5]
            guard let flow = nozzle.flowName.flatMap({ values[$0] }), printer.nozzleCapabilities[logical].flows.contains(where: { $0.value == flow }) else {
                throw StudioPrinterSyncError.incompatible("A reported hotend has an unsupported flow type. Review the nozzle setup manually.")
            }
            counts[logical][flow, default: 0] += 1
        }
        proposed.nozzleConfiguration = counts.enumerated().map { index, values in
            if values.isEmpty { return [.init(volumeType: printer.nozzleCapabilities[index].defaultVolumeType, count: 0)] }
            return values.keys.sorted().map { .init(volumeType: $0, count: values[$0]!) }
        }
        proposed.nozzleVolumeTypes = counts.enumerated().map { index, values in
            values.count > 1 ? 2 : (values.keys.first ?? printer.nozzleCapabilities[index].defaultVolumeType)
        }
        proposed = StudioProfileChoice.adaptingRoutes(proposed, previousPrinter: previous.printers.first { $0.name == current.printer },
                                                     printer: printer, choices: choices)
        try validate(proposed, choices: choices)
        let changes = [printer.displayName, printer.nozzleLabel] + proposed.nozzleConfiguration.enumerated().map { index, values in
            let entries = values.map { "\($0.count) \(StudioNozzleFlow.labels[$0.volumeType] ?? "Unknown")" }.joined(separator: ", ")
            return "\(printer.nozzleCount == 1 ? "Nozzle" : index == 0 ? "Left" : "Right"): \(entries)"
        }
        return .init(selection: proposed, colors: nil, changes: changes, warnings: warnings)
    }

    static func filaments(inventory: StudioPrinterSyncInventory, selected: [String: String], current: ProfileSelection,
                          choices: ProfileCatalogState, currentColors: [String]) throws -> StudioPrinterSyncProposal {
        guard inventory.kind == .filaments, !inventory.slots.isEmpty else { throw StudioPrinterSyncError.noFilaments }
        guard choices.printers.first(where: { $0.name == current.printer })?.printerModel == inventory.model else {
            throw StudioPrinterSyncError.incompatible("Sync printer information first, or choose the connected printer's preset.")
        }
        let count = max(current.filaments.count, inventory.slots.count)
        guard current.filamentMapMode != .customNozzles || count == current.filaments.count else {
            throw StudioPrinterSyncError.incompatible("This project uses individual nozzle groups. Add and assign its extra filaments manually before synchronizing.")
        }
        guard count <= 32, currentColors.count == current.filaments.count,
              currentColors.allSatisfy({ normalizedColor($0) != nil }) else { throw StudioPrinterSyncError.incomplete("project filament colors") }
        var proposed = current
        var colors = currentColors
        var changes: [String] = []
        for (index, slot) in inventory.slots.enumerated() {
            guard let name = selected[slot.id], let preset = choices.filaments.first(where: { $0.name == name && $0.compatible }) else {
                throw StudioPrinterSyncError.incompatible("Choose a compatible slicing preset for \(slot.label) in Sync AMS filaments.")
            }
            if index < proposed.filaments.count {
                proposed.filaments[index] = name; colors[index] = String(slot.color.prefix(7))
            } else {
                proposed.filaments.append(name); colors.append(String(slot.color.prefix(7)))
                proposed.filamentMap.append(slot.logicalExtruder)
                guard proposed.nozzleConfiguration.indices.contains(slot.logicalExtruder - 1) else { throw StudioPrinterSyncError.incomplete("project nozzle setup") }
                guard let printer = choices.printers.first(where: { $0.name == current.printer }),
                      printer.nozzleCapabilities.indices.contains(slot.logicalExtruder - 1) else { throw StudioPrinterSyncError.incomplete("project nozzle capabilities") }
                let candidates = printer.nozzleCapabilities[slot.logicalExtruder - 1].flows.filter { flow in
                    proposed.nozzleConfiguration[slot.logicalExtruder - 1].contains { $0.volumeType == flow.value && $0.count > 0 } &&
                        preset.filamentExtruderVariants.contains(flow.variant)
                }
                guard candidates.count == 1 else { throw StudioPrinterSyncError.incompatible("Configure a single compatible flow for new filament \(index + 1) before synchronizing.") }
                proposed.filamentVolumeMap.append(candidates[0].value)
            }
            changes.append("\(slot.label) → Filament \(index + 1): \(preset.displayName)")
        }
        // Keep existing project slot numbers, painted regions, custom grouping
        // and all additional filaments. Sync does not delete or merge materials.
        try validate(proposed, choices: choices)
        return .init(selection: proposed, colors: colors, changes: changes,
                     warnings: ["Existing parts and painted regions keep their filament numbers. Changing a preset replaces that filament's preset settings.",
                                "Extra project filaments and filament grouping are kept. Review AMS and nozzle assignments before printing.",
                                "External spools and multi-color spool metadata are not synchronized yet."])
    }

    private static func validate(_ selection: ProfileSelection, choices: ProfileCatalogState) throws {
        guard choices.printers.contains(where: { $0.name == selection.printer }),
              choices.processes.contains(where: { $0.name == selection.process && $0.compatible }) else {
            throw StudioPrinterSyncError.incompatible("Choose a compatible process profile before synchronizing.")
        }
        if let issue = StudioProfileChoice.nozzleIssue(selection, printer: choices.printers.first { $0.name == selection.printer }) {
            throw StudioPrinterSyncError.incompatible(issue)
        }
        for index in selection.filaments.indices {
            if let issue = StudioProfileChoice.materialIssue(selection, index: index, choices: choices) { throw StudioPrinterSyncError.incompatible(issue) }
        }
        // Convenience Mode reads the printer's loaded filaments itself
        // (StudioNozzleGroupingSummary hands them to the core), so it syncs too.
    }
}

// MARK: - Filament matching (desktop PresetBundle::sync_ams_list)

/// What desktop Bambu Studio compares when it matches a spool to a preset.
protocol StudioFilamentMatchCandidate {
    var matchName: String { get }
    var matchAlias: String { get }
    var matchFilamentID: String { get }
    var matchSettingID: String { get }
    var matchSystem: Bool { get }
    /// System presets and user presets without a parent (get_preset_base).
    var matchRoot: Bool { get }
    var matchCompatible: Bool { get }
    /// The tray type the printer uses for this preset (get_filament_type:
    /// support filaments become PLA-S / PA-S / ABS-S).
    var matchTrayType: String { get }
    var matchDisplayName: String { get }
}

extension StudioPreset: StudioFilamentMatchCandidate {
    var matchName: String { name }
    var matchAlias: String { alias }
    var matchFilamentID: String { filamentID }
    var matchSettingID: String { settingID }
    var matchSystem: Bool { system == true }
    var matchRoot: Bool { system == true || (system == false && inherits.isEmpty) }
    var matchCompatible: Bool { compatible }
    var matchTrayType: String { device["tray_type"].flatMap { $0.isEmpty ? nil : $0 } ?? filamentType }
    var matchDisplayName: String { displayName }
}

extension StudioFilamentChoice: StudioFilamentMatchCandidate {
    var matchName: String { name }
    var matchAlias: String { "" }
    var matchFilamentID: String { filamentID }
    var matchSettingID: String { settingID }
    // The slot editor offers only compatible system presets.
    var matchSystem: Bool { true }
    var matchRoot: Bool { true }
    var matchCompatible: Bool { true }
    var matchTrayType: String { trayType.isEmpty ? type : trayType }
    var matchDisplayName: String { name }
}

struct StudioFilamentMatch<Preset: StudioFilamentMatchCandidate> {
    enum Kind: Equatable { case exact, generic, kept, fallback }
    let preset: Preset
    let kind: Kind

    /// A short, non-blocking note whenever the spool's own preset isn't used.
    var note: String? {
        switch kind {
        case .exact: return nil
        case .generic: return "Polyform Slicer doesn't have this spool's preset, so it uses \(preset.matchDisplayName)."
        case .kept: return "Polyform Slicer doesn't have this spool's preset, so \(preset.matchDisplayName) is kept."
        case .fallback: return "Polyform Slicer doesn't know this spool, so it uses \(preset.matchDisplayName). Check it before printing."
        }
    }
}

enum StudioFilamentMatcher {
    /// A known system filament ID decides the type; otherwise the reported
    /// tray_type stands (desktop MachineObject::setting_id_to_type).
    static func trayType<P: StudioFilamentMatchCandidate>(filamentID: String, reported: String, presets: [P]) -> String {
        guard !filamentID.isEmpty,
              let system = presets.first(where: { $0.matchSystem && $0.matchFilamentID == filamentID }),
              !system.matchTrayType.isEmpty else { return reported }
        return system.matchTrayType
    }

    /// Exact identity on compatible presets, without a type filter.
    static func exact<P: StudioFilamentMatchCandidate>(filamentID: String, presetID: String, presets: [P]) -> [P] {
        let compatible = presets.filter(\.matchCompatible)
        if !presetID.isEmpty {
            let matched = compatible.filter { $0.matchSettingID == presetID && (filamentID.isEmpty || $0.matchFilamentID == filamentID) }
            if !matched.isEmpty { return matched.sorted { $0.matchName < $1.matchName } }
        }
        guard !filamentID.isEmpty else { return [] }
        return compatible.filter { $0.matchFilamentID == filamentID && $0.matchRoot }.sorted { $0.matchName < $1.matchName }
    }

    /// The compatible system preset named "Generic <type>" ("Generic PETG",
    /// "Generic PETG @BBL H2C 0.4 nozzle"), never a look-alike such as
    /// "Generic PETG HF" or "Generic PETG-CF".
    static func generic<P: StudioFilamentMatchCandidate>(type: String, presets: [P]) -> P? {
        let type = type.trimmingCharacters(in: .whitespaces)
        guard !type.isEmpty else { return nil }
        let base = "Generic " + type
        return presets.filter { preset in
            preset.matchCompatible && preset.matchSystem &&
                [preset.matchName, preset.matchAlias].contains { $0 == base || $0.hasPrefix(base + " @") }
        }.sorted { $0.matchName < $1.matchName }.first
    }

    static func resolve<P: StudioFilamentMatchCandidate>(filamentID: String, presetID: String, reportedType: String, presets: [P],
                                                         current: P? = nil, fallback: Bool = false) -> StudioFilamentMatch<P>? {
        let matches = exact(filamentID: filamentID, presetID: presetID, presets: presets)
        if let first = matches.first {
            let kept = current.flatMap { current in matches.first { $0.matchName == current.matchName } }
            return .init(preset: kept ?? first, kind: .exact)
        }
        let type = trayType(filamentID: filamentID, reported: reportedType, presets: presets)
        if let generic = generic(type: type, presets: presets) { return .init(preset: generic, kind: .generic) }
        if let current { return .init(preset: current, kind: .kept) }
        guard fallback, let first = presets.filter({ $0.matchCompatible && $0.matchSystem }).sorted(by: { $0.matchName < $1.matchName }).first
        else { return nil }
        return .init(preset: first, kind: .fallback)
    }
}

// MARK: - Generic project-only Sync observations

/// These are original, accepted callback facts. No display snapshot, polling,
/// printer command, hardware-health assertion or print permission is involved.
struct StudioPrinterSyncObservedInventory: Equatable, Sendable {
    struct Stamp<Value: Equatable & Sendable>: Equatable, Sendable {
        var value: Value?
        var receipt: StudioH2CObservationReceipt
    }
    struct LegacyNozzle: Equatable, Sendable {
        var diameter: Double
        var type: String?
    }
    struct Unit: Equatable, Sendable {
        var id: Int
        var type: Int
        var binding: Int?
        var explicitInfo: Bool
        var present: Bool
        var trays: [Tray]
    }
    struct Tray: Equatable, Sendable {
        var id: Int
        var present: Bool
        var filamentID: String
        var presetID: String
        var material: String
        var color: String?
    }

    let binding: StudioH2CObservationBinding
    private(set) var generation: UInt64 = 0
    private(set) var modelCode: String?
    private(set) var identityReceipt: StudioH2CObservationReceipt?
    private(set) var legacyNozzle: Stamp<LegacyNozzle>?
    private(set) var modernNozzles: Stamp<[StudioPrinterNozzle]>?
    private(set) var extruders: Stamp<[Int]>?
    private(set) var ams: Stamp<[Unit]>?
    private var lastReceipt: StudioH2CObservationReceipt?
    private var generationsAvailable = true

    var nozzleReceipt: StudioH2CObservationReceipt? { modernNozzles?.receipt ?? legacyNozzle?.receipt }

    init(binding: StudioH2CObservationBinding) { self.binding = binding }

    mutating func invalidate() throws {
        try advance()
        modelCode = nil; identityReceipt = nil; legacyNozzle = nil; modernNozzles = nil; extruders = nil; ams = nil
        // Keep the receipt watermark and generation within this binding.
    }
    private mutating func advance() throws {
        guard generationsAvailable, generation < UInt64.max else { generationsAvailable = false; throw StudioPrinterSyncError.changed }
        generation += 1
    }

    /// Call only after the existing reducer accepted this raw envelope. Its
    /// patch supplies original full/delta semantics and the usable-full test.
    /// Identity is session-bound; only an actual domain callback renews its age.
    mutating func consume(_ data: Data, report: StudioH2CReportPatch?, receipt: StudioH2CObservationReceipt,
                          binding: StudioH2CObservationBinding) throws {
        try consume(report: report, receipt: receipt, binding: binding) {
            guard data.count <= StudioPrinterTelemetryReducer.maximumMessageBytes,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let printValue = root["print"] else { return nil }
            return PrinterJSON(printValue).object
        }
    }

    /// consume(_:report:receipt:binding:) for the envelope the reducer already
    /// parsed (StudioPrinterTelemetryReducer.parse), so the report is parsed once.
    mutating func consume(root: [String: PrinterJSON], report: StudioH2CReportPatch?, receipt: StudioH2CObservationReceipt,
                          binding: StudioH2CObservationBinding) throws {
        try consume(report: report, receipt: receipt, binding: binding) { root["print"]?.object }
    }

    private mutating func consume(report: StudioH2CReportPatch?, receipt: StudioH2CObservationReceipt,
                                  binding: StudioH2CObservationBinding,
                                  printReport: () throws -> [String: PrinterJSON]?) throws {
        guard generationsAvailable, self.binding == binding else { throw StudioPrinterSyncError.changed }
        guard receipt.receivedAt.timeIntervalSince1970.isFinite,
              receipt.receivedUptime.isFinite, receipt.receivedUptime >= 0,
              lastReceipt.map({ receipt.receivedAt >= $0.receivedAt && receipt.receivedUptime >= $0.receivedUptime }) ?? true else {
            throw StudioPrinterSyncError.stale
        }
        lastReceipt = receipt
        guard let report else { return } // Version/ACK never renew inventory.
        guard let raw = try printReport(),
              raw["command"]?.text == "push_status" else { throw StudioPrinterSyncError.incomplete("status report") }
        if let value = raw["printer_type"] {
            let code = value.nonemptyText
            if code != modelCode { legacyNozzle = nil; modernNozzles = nil; extruders = nil; ams = nil }
            modelCode = code.flatMap { StudioDevicePresentation.exactModelName(code: $0) == nil ? nil : $0 }
            identityReceipt = modelCode == nil ? nil : receipt
        }
        let replaceMissing = report.kind == .full && report.usableFull
        let device = raw["device"]?.object
        let malformedDevice = raw["device"] != nil && device == nil
        if replaceMissing || raw["printer_type"] != nil || raw["nozzle_diameter"] != nil || raw["nozzle_type"] != nil ||
            device?["nozzle"] != nil || device?["extruder"] != nil || malformedDevice || raw["ams"] != nil { try advance() }
        // A newer packed nozzle domain must never expose an older legacy one.
        if device?["nozzle"] != nil || malformedDevice {
            legacyNozzle = nil
            modernNozzles = .init(value: (device?["nozzle"]).flatMap(Self.nozzles), receipt: receipt)
        } else if raw["nozzle_diameter"] != nil || raw["nozzle_type"] != nil {
            let diameter = raw["nozzle_diameter"]?.positive
            let type = raw["nozzle_type"]?.nonemptyText
            let validType = raw["nozzle_type"] == nil || type != nil
            let value = diameter.flatMap { validType ? LegacyNozzle(diameter: $0, type: type) : nil }
            legacyNozzle = .init(value: value, receipt: receipt)
            modernNozzles = nil
        } else if replaceMissing { legacyNozzle = nil; modernNozzles = nil }
        if device?["extruder"] != nil || malformedDevice {
            extruders = .init(value: (device?["extruder"]).flatMap(Self.extruderIDs), receipt: receipt)
        } else if replaceMissing { extruders = nil }
        if let rawAMS = raw["ams"] {
            ams = .init(value: Self.units(rawAMS, report: raw, modelCode: modelCode), receipt: receipt)
        } else if replaceMissing { ams = nil }
    }

    func syncInventory(kind: StudioPrinterSyncKind, catalog: ProfileCatalogState,
                       now: StudioH2CObservationReceipt) throws -> StudioPrinterSyncInventory {
        guard generationsAvailable, let code = modelCode, let model = StudioDevicePresentation.exactModelName(code: code) else {
            throw StudioPrinterSyncError.unsupportedModel
        }
        let topology = try Self.topology(model: model, catalog: catalog)
        var result = StudioPrinterSyncInventory(kind: kind, binding: binding, model: model)
        if kind == .printer {
            if topology.count == 1, legacyNozzle != nil {
                let value = try Self.fresh(legacyNozzle, field: "nozzle diameter", now: now)
                result.legacyNozzleDiameter = value.diameter; result.legacyNozzleType = value.type
                return result
            }
            let ids = try Self.fresh(extruders, field: "nozzles", now: now)
            let nozzles = try Self.fresh(modernNozzles, field: "mounted nozzles", now: now)
            guard Set(ids) == Set(topology.map), ids.count == topology.count,
                  Set(nozzles.compactMap(\.id)) == Set(topology.map), nozzles.count == topology.count,
                  nozzles.allSatisfy({ $0.isInfoReliable == true && $0.conditionName == "Normal" }) else {
                throw StudioPrinterSyncError.incomplete("mounted nozzle identities and condition")
            }
            result.nozzles = nozzles.sorted { $0.id! < $1.id! }
            return result
        }
        if topology.count > 1 {
            let ids = try Self.fresh(extruders, field: "nozzles", now: now)
            guard Set(ids) == Set(topology.map), ids.count == topology.count else { throw StudioPrinterSyncError.incomplete("physical extruder identities") }
        }
        let units = try Self.fresh(ams, field: "AMS and spools", now: now)
        for unit in units where unit.present {
            let physical: Int
            if let observed = unit.binding {
                guard topology.map.contains(observed) else { throw StudioPrinterSyncError.incomplete("AMS nozzle binding") }
                physical = observed
            } else {
                // An explicit unknown/unbound info value never uses a fallback.
                guard topology.count == 1, !unit.explicitInfo else { throw StudioPrinterSyncError.incomplete("AMS nozzle binding") }
                physical = topology.map[0] // Authoritative single-tool preset topology.
            }
            guard let logical = topology.map.firstIndex(of: physical) else { throw StudioPrinterSyncError.incomplete("AMS nozzle binding") }
            for tray in unit.trays where tray.present {
                guard let rawColor = tray.color, let color = StudioPrinterSync.normalizedColor(rawColor) else {
                    throw StudioPrinterSyncError.incomplete("loaded filament color")
                }
                result.slots.append(.init(amsID: unit.id, trayID: tray.id, physicalExtruderID: physical,
                    filamentID: tray.filamentID, presetID: tray.presetID, material: tray.material, color: color,
                    logicalExtruderID: logical + 1))
            }
        }
        result.slots.sort { ($0.amsID, $0.trayID) < ($1.amsID, $1.trayID) }
        return result
    }

    private static func topology(model: String, catalog: ProfileCatalogState) throws -> (count: Int, map: [Int]) {
        let variants = catalog.printers.filter { $0.system == true && $0.printerModel == model }
        guard let first = variants.first else { throw StudioPrinterSyncError.noPrinterPreset }
        let map = first.physicalExtruderMap, count = first.nozzleCount
        guard (1...2).contains(count), map.count == count, Set(map).count == count, map.allSatisfy({ $0 >= 0 }),
              variants.allSatisfy({ preset in
                  preset.nozzleCount == count && preset.physicalExtruderMap == map &&
                  preset.nozzleDiameters.count == count && preset.nozzleDiameters.allSatisfy({ $0.isFinite && $0 > 0 }) &&
                  preset.nozzleCapabilities.count == count &&
                  preset.nozzleCapabilities.enumerated().allSatisfy({ $0.element.logicalExtruder == $0.offset + 1 })
              }) else { throw StudioPrinterSyncError.incomplete("consistent printer preset topology") }
        return (count, map)
    }

    private static func nozzles(_ value: PrinterJSON) -> [StudioPrinterNozzle]? {
        guard let entries = value.object?["info"]?.array, !entries.isEmpty, entries.count <= 32 else { return nil }
        var result: [StudioPrinterNozzle] = [], ids = Set<Int>()
        for value in entries {
            guard let entry = value.object, let id = entry["id"]?.nonnegativeInteger, ids.insert(id).inserted,
                  let diameter = entry["diameter"]?.positive, let type = entry["type"]?.nonemptyText,
                  let status = entry["stat"]?.nonnegativeInteger else { return nil }
            result.append(.init(id: id, position: nil, location: nil, diameter: diameter, type: type, status: status,
                filamentID: nil, color: nil, wear: nil))
        }
        return result
    }
    private static func extruderIDs(_ value: PrinterJSON) -> [Int]? {
        guard let object = value.object, let count = object["state"]?.bits(0, 4), (1...2).contains(count),
              let entries = object["info"]?.array, entries.count == Int(count) else { return nil }
        let ids = entries.compactMap { $0.object?["id"]?.nonnegativeInteger }
        guard ids.count == entries.count, Set(ids).count == ids.count else { return nil }
        return ids
    }

    private static func fresh<T: Equatable & Sendable>(_ stamp: Stamp<T>?, field: String, now: StudioH2CObservationReceipt) throws -> T {
        guard let stamp, let value = stamp.value else { throw StudioPrinterSyncError.incomplete(field) }
        let ages = [now.receivedAt.timeIntervalSince(stamp.receipt.receivedAt), now.receivedUptime - stamp.receipt.receivedUptime]
        guard now.receivedAt.timeIntervalSince1970.isFinite, now.receivedUptime.isFinite,
              ages.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 30 }) else { throw StudioPrinterSyncError.stale }
        return value
    }

    private static func units(_ value: PrinterJSON, report: [String: PrinterJSON], modelCode: String?) -> [Unit]? {
        guard let object = value.object, let entries = object["ams"]?.array, entries.count <= 16,
              let unitFlags = object["ams_exist_bits"]?.text, let trayFlags = object["tray_exist_bits"]?.text,
              validHex(unitFlags), validHex(trayFlags) else { return nil }
        var result: [Unit] = [], ids = Set<Int>(), observedUnits = Set<Int>(), observedTrays = Set<Int>()
        for value in entries {
            guard let entry = value.object, let id = entry["id"]?.nonnegativeInteger, ids.insert(id).inserted,
                  let trays = entry["tray"]?.array, trays.count <= 4 else { return nil }
            let explicit = entry["info"] != nil
            let info = entry["info"]?.text
            let type: Int?
            if explicit { type = info.flatMap { hexField($0, offset: 0, count: 4) } }
            else {
                switch modelCode {
                case "BL-P001", "BL-P002", "C11", "C12", "C13": type = 1
                case "N1", "N2S":
                    if let flag = report["flag3"] { type = flag.bits(9, 1).map { $0 == 0 ? 2 : 1 } }
                    else { type = 2 }
                default: type = nil
                }
            }
            guard let type, let unitBit = presenceBits(id: id, tray: 0, type: type)?.unit,
                  let present = bit(unitFlags, unitBit) else { return nil }
            observedUnits.insert(unitBit)
            let rawBinding = info.flatMap { hexField($0, offset: 8, count: 4) }
            let binding = rawBinding == 14 ? nil : rawBinding
            var trayValues: [Tray] = [], trayIDs = Set<Int>()
            for value in trays {
                guard let tray = value.object, let trayID = tray["id"]?.nonnegativeInteger, trayIDs.insert(trayID).inserted,
                      let bits = presenceBits(id: id, tray: trayID, type: type), let loaded = bit(trayFlags, bits.tray) else { return nil }
                guard !loaded || present else { return nil }
                observedTrays.insert(bits.tray)
                trayValues.append(.init(id: trayID, present: loaded, filamentID: tray["tray_info_idx"]?.text ?? "",
                    presetID: tray["setting_id"]?.text ?? "", material: tray["tray_type"]?.text ?? "", color: tray["tray_color"]?.text))
            }
            result.append(.init(id: id, type: type, binding: binding, explicitInfo: explicit, present: present, trays: trayValues))
        }
        // Presence bits without corresponding identities are a partial domain,
        // not proof that no other spools are loaded.
        for offset in 0..<(unitFlags.utf8.count * 4) where bit(unitFlags, offset) == true {
            guard observedUnits.contains(offset) else { return nil }
        }
        for offset in 0..<(trayFlags.utf8.count * 4) where bit(trayFlags, offset) == true {
            guard observedTrays.contains(offset) else { return nil }
        }
        return result
    }

    // Same bounded namespaces as the pinned DevFilaSystem parser. Unknown future
    // IDs/types never alias a legacy AMS unit or a different physical nozzle.
    private static func presenceBits(id: Int, tray: Int, type: Int) -> (unit: Int, tray: Int)? {
        switch type {
        case 1, 2, 3: return (0..<4).contains(id) && (0..<4).contains(tray) ? (id, id * 4 + tray) : nil
        case 4: return (128..<136).contains(id) && tray == 0 ? (4 + id - 128, 16 + id - 128) : nil
        case 5: return (16..<32).contains(id) && (0..<4).contains(tray) ? (12, 24 + tray) : nil
        default: return nil
        }
    }
    private static func validHex(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 128 && text.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
    private static func hexField(_ text: String, offset: Int, count: Int) -> Int? {
        guard validHex(text) else { return nil }
        let digits = Array(text.utf8.reversed())
        var value = 0
        for shift in 0..<count {
            let bitOffset = offset + shift, index = bitOffset / 4
            if index < digits.count {
                let byte = digits[index], nibble = byte <= 57 ? byte - 48 : (byte <= 70 ? byte - 55 : byte - 87)
                value |= Int((nibble >> (bitOffset % 4)) & 1) << shift
            }
        }
        return value
    }
    private static func bit(_ text: String, _ offset: Int) -> Bool? { hexField(text, offset: offset, count: 1).map { $0 == 1 } }
}

/// A read-only preview token. Dates are original callback receipts, not UI
/// delivery times. Comparing it never renews any domain or grants permission.
struct StudioPrinterSyncObservation: Equatable {
    let binding: StudioH2CObservationBinding
    let generation: UInt64
    let identityReceipt: StudioH2CObservationReceipt?
    let nozzleReceipt: StudioH2CObservationReceipt?
    let amsReceipt: StudioH2CObservationReceipt?
}
