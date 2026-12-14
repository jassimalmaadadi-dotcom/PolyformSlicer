import Foundation

/// Project edits only. These values never authorize a printer command or qualify
/// an AMS/nozzle assignment for sending a print.
enum StudioPrinterSyncKind: String, Identifiable {
    case printer, filaments
    var id: String { rawValue }
    var title: String { self == .printer ? "Printer and nozzle settings" : "Use AMS materials and colors" }
}

struct StudioPrinterSyncSlot: Equatable, Identifiable, Sendable {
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
        if (16..<32).contains(amsID), (0..<4).contains(trayID) { return "AMS Lite · Slot \(trayID + 1)" }
        if (128..<136).contains(amsID), trayID == 0 { return "AMS HT \(amsID - 127)" }
        return "AMS \(amsID) · Slot \(trayID + 1)"
    }
    /// Generic project assignment resolved through catalog physicalExtruderMap; nil preserves H2C.
    var logicalExtruderID: Int? = nil
    /// The vendor numbers AMS-3H trays independently of the reported AMS unit ID.
    var legacyTrayID: Int? = nil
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
    /// Only qualified H3C/P3C dock and spool pairs, never inferred from holder position.
    var rackFeeds: [StudioRackInventory.Feed] = []
}

enum StudioPrinterSyncError: Error, LocalizedError {
    case needsConnection, waitingForStatus, incomplete(String), stale, changed, unsupportedModel, conflictingModel
    case noFilaments, noPrinterPreset, ambiguous(String), incompatible(String)
    var errorDescription: String? {
        switch self {
        case .needsConnection: return "Connect in Printers to use the printer’s settings."
        case .waitingForStatus: return "Connected. Waiting for a current printer status report."
        case .incomplete(let field): return "The printer hasn't reported its \(field) yet."
        case .stale: return "Waiting for a current printer report."
        case .changed: return "The printer changed. Waiting for its current settings."
        case .unsupportedModel: return "The connected printer hasn’t reported a supported setup yet. Project settings were kept."
        case .conflictingModel: return "The connected printer reported conflicting model information. Check the selected printer and its connection in Printers."
        case .noFilaments: return "No filaments are loaded in the AMS. Project filaments kept."
        case .noPrinterPreset: return "No compatible preset matches the reported nozzle setup. Project settings were kept."
        case .ambiguous(let value): return "Several presets match \(value). The project material was kept."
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
                        throw StudioPrinterSyncError.incomplete("nozzle binding for AMS unit \(id)")
                    }
                    guard case .known(let color) = tray.color, let normalizedColor = StudioPrinterSync.normalizedColor(color) else {
                        throw StudioPrinterSyncError.incomplete("color for AMS unit \(id), slot \(trayID + 1)")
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

    /// Bambu reports some support trays by the base material (PLA instead
    /// of PLA-S). Only an exact catalog identity can justify that exception.
    /// Return a comparison type without altering the physical report.
    static func verifiedTrayType(of slot: StudioPrinterSyncSlot, catalog: ProfileCatalogState) -> String? {
        let type = trayType(of: slot, catalog: catalog)
        guard !type.isEmpty else { return nil }
        if slot.material.isEmpty || type.caseInsensitiveCompare(slot.material) == .orderedSame { return type }
        guard !slot.filamentID.isEmpty, type.caseInsensitiveCompare(slot.material + "-S") == .orderedSame,
              catalog.filaments.contains(where: {
                  $0.system == true && $0.filamentID == slot.filamentID &&
                  $0.filamentType.caseInsensitiveCompare(slot.material) == .orderedSame && $0.device["tray_type"] == type
              }) else { return nil }
        return type
    }

    static func targetPrinter(inventory: StudioPrinterSyncInventory, diameter: Double, current: ProfileSelection, catalog: ProfileCatalogState) throws -> StudioPreset {
        guard inventory.kind == .printer, diameter.isFinite, diameter > 0 else { throw StudioPrinterSyncError.noPrinterPreset }
        if let selected = catalog.printers.first(where: { $0.name == current.printer }),
           selected.system != true, selected.origin != .project {
            throw StudioPrinterSyncError.incompatible("The current custom printer preset was kept.")
        }
        let matches = catalog.printers.filter { $0.system == true && $0.printerModel == inventory.model &&
            $0.nozzleCount > 0 && $0.nozzleDiameters.count == $0.nozzleCount && $0.nozzleDiameters.allSatisfy { abs($0 - diameter) < 0.0001 } }
        if let retained = matches.first(where: { $0.name == current.printer }) { return retained }
        guard matches.count == 1 else { throw StudioPrinterSyncError.noPrinterPreset }
        return matches[0]
    }

    static func hardware(inventory: StudioPrinterSyncInventory, printer: StudioPreset, current: ProfileSelection,
                         previous: ProfileCatalogState, choices: ProfileCatalogState,
                         combiningAMS: Bool = false) throws -> StudioPrinterSyncProposal {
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
        if !inventory.rackFeeds.isEmpty {
            guard StudioRackPrinter(model: inventory.model) != nil, printer.nozzleCount == 1,
                  inventory.nozzles.isEmpty, inventory.legacyNozzleDiameter == nil else {
                throw StudioPrinterSyncError.incomplete("tool rack")
            }
            for feed in inventory.rackFeeds where abs(feed.nozzleDiameter - printer.nozzleDiameters[0]) < 0.0001 {
                guard printer.nozzleCapabilities[0].flows.contains(where: { $0.value == feed.nozzleFlow }) else {
                    throw StudioPrinterSyncError.incompatible("This rack reports an unsupported nozzle flow.")
                }
                counts[0][feed.nozzleFlow, default: 0] += 1
            }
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
                throw StudioPrinterSyncError.incompatible("A reported hotend has an unsupported flow type. Project settings were kept.")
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
        // A combined sync validates the final palette, not the temporary seed
        // from a different printer that is about to be replaced.
        if !combiningAMS { try validate(proposed, choices: choices) }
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
            throw StudioPrinterSyncError.incompatible("The loaded spools belong to another printer. The project settings were kept.")
        }
        let count = max(current.filaments.count, inventory.slots.count)
        guard current.filamentMapMode != .customNozzles || count == current.filaments.count else {
            throw StudioPrinterSyncError.incompatible("This project uses individual nozzle groups. Those assignments were kept.")
        }
        guard count <= 32, currentColors.count == current.filaments.count,
              currentColors.allSatisfy({ normalizedColor($0) != nil }) else { throw StudioPrinterSyncError.incomplete("project filament colors") }
        var proposed = current
        var colors = currentColors
        var changes: [String] = []
        for (index, slot) in inventory.slots.enumerated() {
            guard let name = selected[slot.id], let preset = choices.filaments.first(where: { $0.name == name && $0.compatible }) else {
                throw StudioPrinterSyncError.incompatible("No compatible preset was found for \(slot.label). The project settings were kept.")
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
                guard candidates.count == 1 else { throw StudioPrinterSyncError.incompatible("Filament \(index + 1) has no unambiguous flow setting. Project settings were kept.") }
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
            throw StudioPrinterSyncError.incompatible("No compatible process profile is available. Project settings were kept.")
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

enum StudioRackPrinter: CaseIterable, Sendable {
    case h3c, p3c

    var name: String { self == .h3c ? "H3C" : "P3C" }
    var model: String { "Bambu Lab " + name }
    var amsName: String { self == .h3c ? "AMS 3H" : "AMS 3P" }
    var slotCount: Int { self == .h3c ? 9 : 7 }
    var trayBase: Int { self == .h3c ? 28 : 37 }
    var amsType: UInt64 { self == .h3c ? 6 : 7 }
    var amsPresenceBit: Int { self == .h3c ? 13 : 14 }
    var holderTypeBits: Int { self == .h3c ? 2 : 4 }

    init?(code: String?) {
        switch code {
        case "N10", "N10-V2": self = .h3c
        case "N11", "N11-V2": self = .p3c
        default: return nil
        }
    }

    init?(model: String?) {
        guard let printer = Self.allCases.first(where: { $0.model == model }) else { return nil }
        self = printer
    }
}

/// A tool changer feeds each dock by its stable nozzle address. A nozzle
/// mounted on the toolhead still has its dock address. The selected slot,
/// nozzle and occupancy must come from the same complete status report.
struct StudioRackInventory: Equatable, Sendable {
    struct Feed: Equatable, Sendable {
        let spool: StudioPrinterSyncSlot
        let nozzleDiameter: Double
        let nozzleFlow: Int
    }
    let feeds: [Feed]

    init?(_ report: [String: PrinterJSON], printer: StudioRackPrinter) {
        guard let device = report["device"]?.object,
              let holder = device["holder"]?.object, holder["stat"]?.integer == 0,
              let flags = holder["info2"]?.nonnegativeInteger, flags & 30 == printer.holderTypeBits,
              let extruder = device["extruder"]?.object, extruder["state"]?.bits(0, 4) == 1,
              let tools = extruder["info"]?.array, tools.count == 1, tools[0].object?["id"]?.integer == 0,
              let rack = device["nozzle"]?.object, let reportedNozzles = rack["info"]?.array,
              let rackState = rack["state"]?.nonnegativeInteger, rackState & 0xff == 0,
              let connectedTools = rack["hc"]?.nonnegativeInteger,
              let existence = rack["exist"]?.nonnegativeInteger, reportedNozzles.count <= printer.slotCount + 1,
              let ams = report["ams"]?.object, let units = ams["ams"]?.array,
              let unitBits = Self.hex(ams["ams_exist_bits"]), unitBits & (1 << printer.amsPresenceBit) != 0,
              let trayBits = Self.hex(ams["tray_exist_bits"]) else { return nil }
        let racks = units.compactMap(\.object).filter { Self.hex($0["info"]).map { $0 & 15 == printer.amsType } == true }
        guard racks.count == 1, let station = racks.first,
              let id = station["id"]?.nonnegativeInteger, (32...63).contains(id),
              units.filter({ $0.object?["id"]?.nonnegativeInteger == id }).count == 1,
              let wiring = Self.hex(station["info"]), [0, 14].contains((wiring >> 8) & 15),
              let spools = station["tray"]?.array, spools.count <= printer.slotCount else { return nil }
        var trays: [Int: [String: PrinterJSON]] = [:]
        for value in spools {
            guard let tray = value.object, let slot = tray["id"]?.nonnegativeInteger,
                  (0..<printer.slotCount).contains(slot), trays.updateValue(tray, forKey: slot) == nil else { return nil }
        }
        var positions = Set<Int>(), addresses = Set<Int>(), result: [Feed] = []
        for value in reportedNozzles {
            guard let nozzle = value.object, let position = nozzle["id"]?.nonnegativeInteger,
                  position == 0 || (16..<(16 + printer.slotCount)).contains(position),
                  positions.insert(position).inserted else { return nil }
            if existence & (1 << position) == 0 {
                if position >= 16, let address = nozzle["addr_id"]?.nonnegativeInteger,
                   (0..<printer.slotCount).contains(address), connectedTools & (1 << address) != 0 { return nil }
                continue
            }
            guard let address = nozzle["addr_id"]?.nonnegativeInteger, (0..<printer.slotCount).contains(address),
                  addresses.insert(address).inserted, position == 0 || position == address + 16 else { return nil }
            let trayIndex = printer.trayBase + address
            guard flags & (1 << (5 + address)) != 0, trayBits & (1 << trayIndex) != 0,
                  let tray = trays[address], let material = tray["tray_type"]?.nonemptyText,
                  let rawColor = tray["tray_color"]?.nonemptyText, let color = StudioPrinterSync.normalizedColor(rawColor),
                  let diameter = nozzle["diameter"]?.positive, let type = nozzle["type"]?.nonemptyText,
                  let state = nozzle["stat"]?.nonnegativeInteger else { continue }
            let hotend = StudioPrinterNozzle(id: position, position: nil, location: nil, diameter: diameter,
                type: type, status: state, filamentID: nil, color: nil, wear: nil)
            guard hotend.isInfoReliable == true, hotend.conditionName == "Normal",
                  let flow = hotend.flowName.flatMap({ ["Standard": 0, "High Flow": 1][$0] }) else { continue }
            // AMS 3P lacks a feeder motor and needs filament already engaged.
            // An occupied nozzle on either rack must match its actual slot.
            let engagement = (state >> 6) & 7
            guard engagement == 2 || (printer == .h3c && engagement == 0) else { continue }
            if state & 0x1e0 != 0, nozzle["snow"]?.integer != ((id << 8) | address) { continue }
            let spool = StudioPrinterSyncSlot(amsID: id, trayID: address, physicalExtruderID: 0,
                filamentID: tray["tray_info_idx"]?.text ?? "", presetID: tray["setting_id"]?.text ?? "",
                material: material, color: color, logicalExtruderID: 1, legacyTrayID: trayIndex)
            result.append(.init(spool: spool, nozzleDiameter: diameter, nozzleFlow: flow))
        }
        feeds = result.sorted { $0.spool.trayID < $1.spool.trayID }
    }

    private static func hex(_ value: PrinterJSON?) -> UInt64? {
        guard let string = value?.nonemptyText, string.utf8.count <= 16 else { return nil }
        return UInt64(string, radix: 16)
    }
}

/// The reviewed rack routing frozen for this exact package.
struct StudioRackPrintReview: Equatable, Sendable {
    let printer: StudioRackPrinter
    let binding: StudioH2CObservationBinding
    let archiveSHA256: String
    let plate: Int
    let feeds: [StudioRackInventory.Feed]
    let v0: [Int]
    let v1: [[String: Int]]

    func matches(_ fields: [String: Any]) -> Bool {
        guard fields["command"] as? String == "project_file", fields["param"] as? String == "Metadata/plate_\(plate).gcode",
              fields["use_ams"] as? Bool == true, fields["ams_mapping"] as? [Int] == v0,
              fields["ams_mapping2"] as? [[String: Int]] == v1, fields["nozzle_mapping"] == nil,
              !feeds.isEmpty, v0.count == v1.count else { return false }
        let slots = feeds.map(\.spool)
        var used = Set<String>()
        for (tray, mapping) in zip(v0, v1) {
            if tray == -1 {
                guard mapping == ["ams_id": 0xff, "slot_id": 0xff] else { return false }
                continue
            }
            guard let slot = slots.first(where: {
                $0.legacyTrayID == tray && mapping == ["ams_id": $0.amsID, "slot_id": $0.trayID]
            }), used.insert(slot.id).inserted else { return false }
        }
        return used.count == feeds.count
    }
}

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
    static let a1MiniCode = "N1"
    static let a1MiniModel = "Bambu Lab A1 mini"
    static let a1Code = "N2S"
    static let a1Model = "Bambu Lab A1"
    static let a1FamilyModels = [a1MiniModel, a1Model]
    private static let a1FamilyCodes = [a1MiniCode, a1Code]
    private static let p1sCode = "C12"
    private enum VersionModel: Equatable, Sendable {
        case confirmedForSync(String)
        case ambiguous
        case otherOrAmbiguous
    }
    private var statusModel: PrinterJSON?
    private var versionModel: VersionModel?
    private var versionProduct: String?
    private var versionIdentityReceipt: StudioH2CObservationReceipt?
    private var deferredAMS: Stamp<[String: PrinterJSON]>?
    var modelConflict: Bool {
        switch versionModel {
        case let .confirmedForSync(code): return statusModel.map { $0.text != code } ?? false
        case .ambiguous: return true
        case .otherOrAmbiguous:
            return statusModel?.text == Self.a1MiniCode ||
                StudioPrinterIdentityPolicy.hasConflictingProduct(model: statusModel?.text, product: versionProduct)
        case nil: return false
        }
    }
    private var verifiedVersionCode: String? {
        if case let .confirmedForSync(code) = versionModel { return code }
        return nil
    }
    var usesVersionIdentity: Bool { verifiedVersionCode != nil && statusModel == nil }
    var modelCode: String? {
        guard !modelConflict else { return nil }
        if let raw = statusModel?.nonemptyText, StudioDevicePresentation.exactModelName(code: raw) != nil { return raw }
        return usesVersionIdentity ? verifiedVersionCode : nil
    }
    private var isA1Family: Bool { modelCode.map(Self.a1FamilyCodes.contains) ?? false }
    var blocksSnapshotFallback: Bool { modelConflict || (statusModel != nil && modelCode == nil) }
    private(set) var identityReceipt: StudioH2CObservationReceipt?
    private(set) var legacyNozzle: Stamp<LegacyNozzle>?
    private(set) var modernNozzles: Stamp<[StudioPrinterNozzle]>?
    struct ExternalHolder: Equatable, Sendable {
        let id: Int
        let material: String
        static func read(_ raw: [String: PrinterJSON]) -> Self? {
            guard let source = raw["vir_slot"] ?? raw["vt_tray"] else { return nil }
            let entries = source.array ?? [source]
            guard entries.count == 1, let holder = entries[0].object,
                  let token = holder["id"]?.integerTokenText, let id = Int(token),
                  [254, 255].contains(id), String(id) == token,
                  let material = holder["tray_type"]?.nonemptyText,
                  !material.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .init(id: id, material: material)
        }
    }
    private var externalHolder: Stamp<ExternalHolder>?
    func currentExternalHolder(now: StudioH2CObservationReceipt) -> ExternalHolder? {
        guard !modelConflict, generationsAvailable else { return nil }
        return try? Self.fresh(externalHolder, field: "external spool", now: now)
    }
    private var toolRack: Stamp<StudioRackInventory>?
    private(set) var extruders: Stamp<[Int]>?
    private(set) var ams: Stamp<[Unit]>?
    private var lastReceipt: StudioH2CObservationReceipt?
    private var generationsAvailable = true

    var nozzleReceipt: StudioH2CObservationReceipt? { modernNozzles?.receipt ?? legacyNozzle?.receipt }

    init(binding: StudioH2CObservationBinding) { self.binding = binding }

    mutating func invalidate() throws {
        try advance()
        statusModel = nil; versionModel = nil; versionProduct = nil; versionIdentityReceipt = nil
        identityReceipt = nil; legacyNozzle = nil; modernNozzles = nil; extruders = nil; ams = nil; deferredAMS = nil; externalHolder = nil
        toolRack = nil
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
            try StudioPrinterTelemetryReducer.parse(data).tree
        }
    }

    /// consume(_:report:receipt:binding:) for the envelope the reducer already
    /// parsed (StudioPrinterTelemetryReducer.parse), so the report is parsed once.
    mutating func consume(root: [String: PrinterJSON], report: StudioH2CReportPatch?, receipt: StudioH2CObservationReceipt,
                          binding: StudioH2CObservationBinding) throws {
        try consume(report: report, receipt: receipt, binding: binding) { root }
    }

    private mutating func consume(report: StudioH2CReportPatch?, receipt: StudioH2CObservationReceipt,
                                  binding: StudioH2CObservationBinding,
                                  envelope: () throws -> [String: PrinterJSON]) throws {
        guard generationsAvailable, self.binding == binding else { throw StudioPrinterSyncError.changed }
        guard receipt.receivedAt.timeIntervalSince1970.isFinite,
              receipt.receivedUptime.isFinite, receipt.receivedUptime >= 0,
              lastReceipt.map({ receipt.receivedAt >= $0.receivedAt && receipt.receivedUptime >= $0.receivedUptime }) ?? true else {
            throw StudioPrinterSyncError.stale
        }
        lastReceipt = receipt
        let root = try envelope()
        if let info = root["info"]?.object, info["command"]?.text == "get_version", info["result"]?.text != "fail" {
            try observeVersion(info, receipt: receipt)
        }
        guard let report else { return }
        guard let raw = root["print"]?.object,
              raw["command"]?.text == "push_status" else { throw StudioPrinterSyncError.incomplete("status report") }
        if let value = raw["printer_type"] {
            let previousCode = modelCode
            statusModel = value
            if previousCode != modelCode || modelConflict {
                legacyNozzle = nil; modernNozzles = nil; extruders = nil; ams = nil; deferredAMS = nil; externalHolder = nil
            }
            identityReceipt = modelCode == nil ? nil : receipt
        }
        let replaceMissing = report.kind == .full && report.usableFull
        if replaceMissing {
            externalHolder = .init(value: ExternalHolder.read(raw), receipt: receipt)
        } else if raw["vt_tray"] != nil || raw["vir_slot"] != nil {
            // A patch can retire a choice. Only a complete report can prove
            // that no second holder or conflicting source exists.
            externalHolder = nil
        }
        let invalidatesInferredAMS = !replaceMissing && raw["flag3"].map { $0.bits(9, 1) != 0 } == true
        let invalidatesCurrentAMS = invalidatesInferredAMS && isA1Family &&
            ams?.value?.contains(where: { !$0.explicitInfo }) == true
        let invalidatesDeferredAMS = invalidatesInferredAMS && deferredAMS != nil
        let device = raw["device"]?.object
        let malformedDevice = raw["device"] != nil && device == nil
        if let printer = StudioRackPrinter(code: modelCode) {
            if replaceMissing {
                toolRack = .init(value: StudioRackInventory(raw, printer: printer), receipt: receipt)
            } else if malformedDevice || device?["nozzle"] != nil || device?["extruder"] != nil ||
                        device?["holder"] != nil || raw["ams"] != nil {
                // A partial change may revoke this reviewed layout. Only a
                // new complete report can supply a replacement.
                toolRack = nil
            }
        } else {
            toolRack = nil
        }
        if replaceMissing || invalidatesCurrentAMS || invalidatesDeferredAMS ||
            raw["printer_type"] != nil || raw["nozzle_diameter"] != nil || raw["nozzle_type"] != nil ||
            device?["nozzle"] != nil || device?["extruder"] != nil || malformedDevice || raw["ams"] != nil { try advance() }
        // Older AMS Lite reports infer unit type from this flag even when a
        // delta carries no tray fields. Retire the old inventory and its replay.
        if invalidatesCurrentAMS { ams = nil }
        if invalidatesDeferredAMS { deferredAMS = nil }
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
            deferredAMS = replaceMissing && statusModel == nil
                ? .init(value: raw.filter { ["ams", "flag3"].contains($0.key) }, receipt: receipt) : nil
            let units = Self.units(rawAMS, report: raw, modelCode: modelCode)
            if (isA1Family || usesVersionIdentity) && !replaceMissing {
                // Deltas can invalidate a review, but never create or renew one.
                if units != ams?.value { ams = nil }
            } else { ams = .init(value: units, receipt: receipt) }
        } else if replaceMissing { ams = nil; deferredAMS = nil }
    }

    private mutating func observeVersion(_ info: [String: PrinterJSON], receipt: StudioH2CObservationReceipt) throws {
        let modules = info["module"]?.array?.compactMap(\.object) ?? []
        let ota = modules.filter { $0["name"]?.text == "ota" }
        let hardware = modules.filter { $0["name"]?.text == "esp32" }
        let product = ota.count == 1 ? ota[0]["product_name"]?.nonemptyText : nil
        let rawProjects = (ota + hardware).compactMap { $0["project_name"] }
        let projects = rawProjects.compactMap(\.nonemptyText)
        let familyProject = projects.contains(where: Self.a1FamilyCodes.contains)
        // Some replies carry firmware metadata or only acknowledge the query.
        // They cannot replace model evidence from this authenticated session.
        guard product != nil || ota.count > 1 || familyProject ||
                (verifiedVersionCode != nil && !projects.isEmpty) else { return }
        let uniqueModules = ota.count == 1 && hardware.count == 1 && info["module"]?.array?.count == modules.count
        let ap05 = uniqueModules && hardware[0]["hw_ver"]?.text == "AP05" &&
            (info["result"] == nil || info["result"]?.text == "success") && rawProjects.count == projects.count
        // A1 mini 01.04.00.00 (ha-bambulab #1257) omits product_name.
        // The two matching N1 projects must be in this one AP05 reply.
        // Neither the board alone nor a single project identifies a mini.
        let miniProjects = ap05 && ota[0]["product_name"] == nil &&
            projects == [Self.a1MiniCode, Self.a1MiniCode] &&
            (hardware[0]["product_name"] == nil || hardware[0]["product_name"]?.text == "" ||
             hardware[0]["product_name"]?.text == Self.a1MiniModel) &&
            (versionProduct == nil || versionProduct == Self.a1MiniModel) &&
            (verifiedVersionCode == nil || verifiedVersionCode == Self.a1MiniCode)
        let confirmedMini = miniProjects ||
            (ap05 && product == Self.a1MiniModel && projects.allSatisfy { $0 == Self.a1MiniCode })
        // The A1 capture uses N2S on both the OTA and ESP32 modules, with
        // no product_name. AP05 alone is shared by the A1 family.
        let confirmedA1 = ap05 && projects == [Self.a1Code, Self.a1Code] &&
            (product == nil || product == Self.a1Model)
        // P1S can omit printer_type. Require the exact OTA product and the
        // accompanying board report on the same authenticated session.
        let confirmedP1S = uniqueModules && product == "Bambu Lab P1S" && hardware[0]["hw_ver"]?.text == "AP04" &&
            projects.allSatisfy { $0 == Self.p1sCode }
        let previousCode = modelCode
        let previousConflict = modelConflict
        if let product { versionProduct = product }
        if confirmedMini || confirmedA1 {
            versionModel = .confirmedForSync(confirmedMini ? Self.a1MiniCode : Self.a1Code)
        } else if confirmedP1S {
            versionModel = .confirmedForSync(Self.p1sCode)
        } else if verifiedVersionCode != nil || versionModel == .ambiguous || familyProject ||
                    ota.contains(where: { $0["product_name"]?.nonemptyText == Self.a1MiniModel }) {
            versionModel = .ambiguous
        } else {
            versionModel = .otherOrAmbiguous
        }
        if previousCode != modelCode || previousConflict != modelConflict {
            try advance()
            if modelConflict || previousCode != nil {
                legacyNozzle = nil; modernNozzles = nil; extruders = nil; ams = nil; deferredAMS = nil; externalHolder = nil
            } else if usesVersionIdentity, let deferred = deferredAMS, let raw = deferred.value, let value = raw["ams"] {
                ams = .init(value: Self.units(value, report: raw, modelCode: modelCode), receipt: deferred.receipt)
            }
        }
        if usesVersionIdentity {
            if versionIdentityReceipt == nil { versionIdentityReceipt = receipt }
            identityReceipt = versionIdentityReceipt
        } else {
            versionIdentityReceipt = nil
            if statusModel == nil { identityReceipt = nil }
        }
    }

    func rackFeeds(for printer: StudioRackPrinter, now: StudioH2CObservationReceipt) throws -> [StudioRackInventory.Feed] {
        guard !modelConflict, generationsAvailable, StudioRackPrinter(code: modelCode) == printer else {
            throw StudioPrinterSyncError.unsupportedModel
        }
        return try Self.fresh(toolRack, field: "hotends and " + printer.amsName, now: now).feeds
    }

    func syncInventory(kind: StudioPrinterSyncKind, catalog: ProfileCatalogState,
                       now: StudioH2CObservationReceipt) throws -> StudioPrinterSyncInventory {
        if modelConflict { throw StudioPrinterSyncError.conflictingModel }
        guard generationsAvailable, let code = modelCode, StudioRackPrinter(code: code) == nil,
              let model = StudioDevicePresentation.exactModelName(code: code) else {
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
        if code == Self.a1MiniCode {
            guard units.allSatisfy({ $0.id == 0 && $0.type == 2 }) else {
                throw StudioPrinterSyncError.incomplete("supported AMS Lite slot identities")
            }
        }
        for unit in units where unit.present {
            let physical: Int
            if let observed = unit.binding {
                guard topology.map.contains(observed) else { throw StudioPrinterSyncError.incomplete("nozzle binding for AMS unit \(unit.id)") }
                physical = observed
            } else {
                // An explicit unknown/unbound info value never uses a fallback.
                guard topology.count == 1, !unit.explicitInfo else { throw StudioPrinterSyncError.incomplete("nozzle binding for AMS unit \(unit.id)") }
                physical = topology.map[0] // Authoritative single-tool preset topology.
            }
            guard let logical = topology.map.firstIndex(of: physical) else { throw StudioPrinterSyncError.incomplete("nozzle binding for AMS unit \(unit.id)") }
            for tray in unit.trays where tray.present {
                guard let rawColor = tray.color, let color = StudioPrinterSync.normalizedColor(rawColor) else {
                    throw StudioPrinterSyncError.incomplete("color for AMS unit \(unit.id), slot \(tray.id + 1)")
                }
                // Clearing a spool on the printer can leave the presence bit
                // set while resetting its material, IDs and color together.
                guard color != "#00000000" || !tray.material.isEmpty || !tray.filamentID.isEmpty || !tray.presetID.isEmpty else {
                    throw StudioPrinterSyncError.incompatible("AMS unit \(unit.id), slot \(tray.id + 1) needs filament settings. Set them on the printer, then refresh. Project filaments are kept.")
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
                  let present = bit(unitFlags, unitBit), observedUnits.insert(unitBit).inserted else { return nil }
            let rawBinding = info.flatMap { value -> Int? in
                // Require the binding digit for an explicit AMS Lite claim.
                // Other models retain their compact, zero-padded encoding.
                guard modelCode != a1MiniCode || value.utf8.count >= 3 else { return nil }
                return hexField(value, offset: 8, count: 4)
            }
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
    var usesVersionIdentity = false
}

extension StudioPrinterSync {
    private struct LoadedMaterial {
        let slot: StudioPrinterSyncSlot
        let preset: StudioPreset
        let rgb: String
        let flow: Int
    }

    /// A single, fully validated project edit. The stable keys for paint are
    /// project row numbers. AMS order is meaningful only for an untouched plate.
    static func automaticDraft(inputs: StudioPrinterSyncAction.AutomaticInventory, printer: StudioPreset,
                               current: ProfileSelection, colors: [String], previous: ProfileCatalogState,
                               choices: ProfileCatalogState, untouched: Bool,
                               origin: StudioPrinterSyncAction.AutomaticOrigin?,
                               explicit: [Int: StudioPrinterSyncSlot] = [:], usedRows: Set<Int>? = nil,
                               remainingBySlotID: [String: Int] = [:], restoring: Bool = false) throws -> StudioPrinterSyncAction.AutomaticDraft {
        let hardware = inputs.hardware
        guard !current.severalSizes, colors.count == current.filaments.count, !colors.isEmpty, colors.count <= 32,
              colors.allSatisfy({ normalizedColor($0) != nil }) else {
            throw StudioPrinterSyncError.incompatible("Your custom nozzle sizes or project colors were kept.")
        }
        let base = try self.hardware(inventory: hardware, printer: printer, current: current,
                                     previous: previous, choices: choices, combiningAMS: true)
        var selection = base.selection
        if previous.processes.contains(where: { $0.name == current.process && $0.origin == .user }),
           selection.process != current.process || !choices.processes.contains(where: {
               $0.name == current.process && $0.origin == .user && $0.compatible
           }) {
            throw StudioPrinterSyncError.incompatible("Your saved process isn’t compatible with this printer setup. Its settings were kept.")
        }
        // A system preset with a matching alias cannot carry user tuning.
        // Check before row protection, since hardware() already remaps names.
        if restoring || current.printer != printer.name {
            for (index, name) in current.filaments.enumerated() where previous.filaments.contains(where: {
                $0.name == name && $0.origin == .user
            }) {
                guard selection.filaments[index] == name, choices.filaments.contains(where: {
                    $0.name == name && $0.origin == .user && $0.compatible
                }) else {
                    throw StudioPrinterSyncError.incompatible("Your saved filament isn’t compatible with this printer setup. Its settings were kept.")
                }
            }
        }
        if !current.filamentMapMode.isAutomatic {
            // Do not erase a hand-authored group or reinterpret its side.
            guard let old = previous.printers.first(where: { $0.name == current.printer }),
                  old.printerModel == printer.printerModel else {
                throw StudioPrinterSyncError.incompatible("The project’s manual grouping belongs to another printer.")
            }
        }
        var draft = StudioPrinterSyncAction.AutomaticDraft(selection: selection, colors: colors)
        if let origin {
            draft.protected = origin.protected
            // The preset browser substitutes machine-specific names. Only
            // accept a round trip to the exact, previously synced system
            // material. A changed swatch or custom preset is still an edit.
            func rematchedSystemMaterial(_ index: Int) -> Bool {
                guard restoring, origin.slots[index] != nil, current.printer != printer.name,
                      selection.filaments[index] == origin.filaments[index],
                      let source = previous.filaments.first(where: { $0.name == current.filaments[index] }),
                      let target = choices.filaments.first(where: { $0.name == origin.filaments[index] }),
                      source.origin == .system, target.origin == .system, target.compatible,
                      !source.filamentID.isEmpty, source.filamentID == target.filamentID else { return false }
                return !source.alias.isEmpty && source.alias == target.alias
            }
            for index in current.filaments.indices {
                guard origin.colors.indices.contains(index), origin.filaments.indices.contains(index),
                      origin.colors[index] == colors[index],
                      origin.filaments[index] == current.filaments[index] || rematchedSystemMaterial(index) else {
                    draft.protected.insert(index)
                    continue
                }
            }
        }
        let slots = inputs.spools?.slots.sorted { ($0.amsID, $0.trayID) < ($1.amsID, $1.trayID) } ?? []
        if let inventory = inputs.spools {
            guard inventory.binding == hardware.binding, inventory.model == hardware.model, inventory.kind == .filaments,
                  Set(slots.map(\.id)).count == slots.count else { throw StudioPrinterSyncError.changed }
        }
        let rack = StudioRackPrinter(model: hardware.model)
        let supported = slots.compactMap { slot -> LoadedMaterial? in
            let side = slot.logicalExtruder - 1
            guard printer.nozzleCapabilities.indices.contains(side),
                  selection.nozzleConfiguration.indices.contains(side),
                  let rgb = StudioProjectSpoolMatcher.rgb(slot.color) else { return nil }
            let exact = candidates(for: slot, catalog: choices)
            guard exact.count <= 1,
                  let resolved = resolve(slot, catalog: choices),
                  let type = verifiedTrayType(of: slot, catalog: choices),
                  resolved.preset.matchTrayType.caseInsensitiveCompare(type) == .orderedSame
            else { return nil }
            let capability = printer.nozzleCapabilities[side]
            let flows = capability.flows.compactMap { flow -> Int? in
                guard selection.nozzleConfiguration[side].contains(where: { $0.count > 0 && $0.volumeType == flow.value }),
                      resolved.preset.filamentExtruderVariants.contains(flow.variant) else { return nil }
                return flow.value
            }
            let flow: Int
            if rack != nil {
                guard let feed = hardware.rackFeeds.first(where: { $0.spool == slot }),
                      abs(feed.nozzleDiameter - printer.nozzleDiameters[side]) < 0.0001,
                      flows.contains(feed.nozzleFlow) else { return nil }
                flow = feed.nozzleFlow
            } else {
                guard let first = flows.first, flows.count == 1 || flows.contains(capability.defaultVolumeType) else { return nil }
                flow = flows.contains(capability.defaultVolumeType) ? capability.defaultVolumeType : first
            }
            return LoadedMaterial(slot: slot, preset: resolved.preset, rgb: rgb, flow: flow)
        }
        func compatible(_ row: Int, _ item: LoadedMaterial) -> Bool {
            guard let material = previous.filaments.first(where: { $0.name == current.filaments[row] }),
                  !material.matchTrayType.isEmpty,
                  material.matchTrayType.caseInsensitiveCompare(item.preset.matchTrayType) == .orderedSame else { return false }
            // A saved custom material can carry its own tuning. Keep the row
            // and offer the spool separately when the ID or flow doesn't fit.
            if material.origin == .user && selection.filaments[row] == material.name {
                let sameSetting = !material.settingID.isEmpty && material.settingID == item.slot.presetID
                let hasBothClasses = !material.filamentID.isEmpty && !item.slot.filamentID.isEmpty
                guard hasBothClasses ? material.filamentID == item.slot.filamentID : sameSetting,
                      let variant = printer.nozzleCapabilities[item.slot.logicalExtruder - 1].flows.first(where: { $0.value == item.flow }),
                      material.filamentExtruderVariants.contains(variant.variant) else { return false }
            }
            if !current.filamentMapMode.isAutomatic {
                guard current.filamentMap.indices.contains(row), current.filamentMap[row] == item.slot.logicalExtruder,
                      current.filamentVolumeMap.indices.contains(row), current.filamentVolumeMap[row] == item.flow else { return false }
            }
            return true
        }
        var reserved = Set<String>()
        func bind(_ item: LoadedMaterial, at row: Int) {
            let slot = item.slot
            if row == selection.filaments.count {
                selection.filaments.append(item.preset.name)
                selection.filamentMap.append(slot.logicalExtruder)
                selection.filamentVolumeMap.append(item.flow)
                draft.colors.append(item.rgb)
            } else {
                let prior = previous.filaments.first { $0.name == current.filaments[row] }
                // Keep compatible user and embedded presets. A matching tray
                // type alone does not license discarding local material tuning.
                if untouched || prior?.origin == .system { selection.filaments[row] = item.preset.name }
                if !StudioProjectSpoolMatcher.coloursMatch(draft.colors[row], item.rgb) {
                    draft.colors[row] = item.rgb
                }
                if selection.filamentMapMode.isAutomatic {
                    selection.filamentMap[row] = slot.logicalExtruder
                    selection.filamentVolumeMap[row] = item.flow
                }
            }
            draft.slots[row] = slot
            reserved.insert(slot.id)
        }
        guard selection.filamentMap.count == current.filaments.count,
              selection.filamentVolumeMap.count == current.filaments.count else {
            throw StudioPrinterSyncError.incomplete("filament routing")
        }
        if untouched && current.filamentMapMode.isAutomatic && !supported.isEmpty {
            // Bambu Sidebar::run_sync_dialog uses direct overwrite on an empty
            // plate. Rebuild all parallel rows, including on a shorter refill.
            selection.filaments.removeAll()
            selection.filamentMap.removeAll()
            selection.filamentVolumeMap.removeAll()
            selection.filamentNozzleMap = [1]
            draft.colors.removeAll()
            draft.protected.removeAll()
            for (row, item) in supported.prefix(32).enumerated() { bind(item, at: row) }
        } else {
            // A spare palette row, including an old automatic binding, must
            // never claim the best tray ahead of a printed part or support.
            let active = current.filaments.indices.filter { usedRows?.contains($0) ?? true }
            for row in active {
                if let slot = explicit[row], slots.contains(slot), !reserved.contains(slot.id),
                   StudioProjectSpoolMatcher.coloursMatch(colors[row], slot.color),
                   let item = supported.first(where: { $0.slot == slot }), compatible(row, item) {
                    if draft.protected.contains(row) {
                        draft.slots[row] = slot
                        reserved.insert(slot.id)
                    } else { bind(item, at: row) }
                } else if draft.protected.contains(row), let address = origin?.slots[row]?.id {
                    reserved.insert(address)
                }
            }
            // Default populated-project mode in SyncAmsDialog. Rank all
            // eligible pairs together so an early row cannot take another
            // material's exact identity, even with identical swatches.
            let rows = active.filter { draft.slots[$0] == nil && !draft.protected.contains($0) }
            let sources = rows.map { row -> StudioAMSPairing.Material in
                let preset = previous.filaments.first { $0.name == current.filaments[row] }
                // SyncAmsDialog sends the filament class only. Print can
                // additionally prefer a saved setting ID for a sliced job.
                return .init(settingID: "", filamentID: preset?.filamentID ?? "", color: colors[row])
            }
            let bound = Set(draft.slots.values.map(\.id))
            let available = supported.filter { !reserved.contains($0.slot.id) || bound.contains($0.slot.id) }
            let used = Set(available.indices.filter { bound.contains(available[$0].slot.id) })
            let targets = available.map {
                StudioAMSPairing.Material(settingID: $0.slot.presetID, filamentID: $0.slot.filamentID, color: $0.slot.color,
                                         remaining: remainingBySlotID[$0.slot.id])
            }
            let assignments = StudioAMSPairing.assign(sources: sources, targets: targets,
                colorFirst: rack != nil, reuse: rack == nil ? .fallback : .none, alreadyUsed: used) { source, target in
                compatible(rows[source], available[target])
            }
            for source in rows.indices {
                guard let target = assignments[source] else { continue }
                bind(available[target], at: rows[source])
            }
            // Refill an unused, automatically seeded address only after all
            // active rows are matched. Repeated refills must not grow the list.
            if let usedRows, let origin {
                for row in current.filaments.indices where !usedRows.contains(row) {
                    guard let old = origin.slots[row], !reserved.contains(old.id) else { continue }
                    if draft.protected.contains(row) { reserved.insert(old.id); continue }
                    if let item = supported.first(where: { $0.slot.id == old.id && compatible(row, $0) }) {
                        bind(item, at: row)
                    }
                }
            }
            // PresetBundle::sync_ams_list defaults to appending unused
            // preset/color pairs. Duplicate trays do not grow a mapped palette.
            // Existing model/paint rows are never merged, even on the same tray.
            if current.filamentMapMode != .customNozzles {
                for item in supported where !reserved.contains(item.slot.id) {
                    if selection.filaments.indices.contains(where: {
                        selection.filaments[$0] == item.preset.name &&
                        StudioProjectSpoolMatcher.coloursMatch(draft.colors[$0], item.rgb)
                    }) {
                        reserved.insert(item.slot.id)
                        continue
                    }
                    if selection.filaments.count < 32 { bind(item, at: selection.filaments.count) }
                }
            }
        }
        draft.unmatched = slots.filter { !reserved.contains($0.id) }.count
        draft.changedColors = draft.colors.indices.filter { !colors.indices.contains($0) || colors[$0] != draft.colors[$0] }
        draft.selection = selection
        try validate(selection, choices: choices)
        return draft
    }
}
