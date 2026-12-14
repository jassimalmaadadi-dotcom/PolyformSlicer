import Foundation

/// Automatic sync reconciles verified printer settings and AMS colors in
/// one project edit. Paint and object assignments keep their row numbers.
/// This never sends a command to the printer.
enum StudioPrinterSyncAction {
    struct Review: Equatable {
        let project: UUID
        let generation: Int
        let revision: UInt64
        let session: UUID
        let printerModel: String?
        let hardware: StudioPrinterSyncInventory?

        @MainActor init(model: StudioModel, device: StudioDeviceStore, hardware: StudioPrinterSyncInventory?) {
            project = model.historyProjectID
            generation = model.lane.generation
            revision = model.profileRevision
            session = device.activitySessionID
            printerModel = device.reportedSetupModel
            self.hardware = hardware
        }

        @MainActor func validate(model: StudioModel, device: StudioDeviceStore) throws {
            guard project == model.historyProjectID, generation == model.lane.generation,
                  revision == model.profileRevision else {
                throw StudioProblem.message("The project changed. Review the printer setup again.")
            }
            guard session == device.activitySessionID, printerModel == nil || printerModel == device.reportedSetupModel else {
                throw StudioPrinterSyncError.changed
            }
            if let hardware, try device.printerSyncInventory(.printer, catalog: model.catalog) != hardware {
                throw StudioPrinterSyncError.changed
            }
        }
    }

    struct NozzleChoice: Equatable {
        let reported: [Double]
        let available: [Double]
        let review: Review

        var sizes: [Double] {
            available.filter { size in reported.contains { abs($0 - size) < 0.0001 } }
        }
    }

    enum Outcome: Equatable {
        /// Applied; the text says what changed ("Synced 6 filaments and both nozzles").
        case synced(String)
        /// The project already matches the printer.
        case unchanged(String)
        /// No fresh report from a connected printer.
        case needsConnection
        /// A real choice: the reported nozzle sizes don't pick one preset.
        case chooseNozzle(NozzleChoice)
        case failed(String)
    }

    static let connectText = "Connect to your printer to sync."

    /// Healthy, reliably reported nozzle sizes.
    static func sizes(_ inventory: StudioPrinterSyncInventory) -> [Double] {
        if let diameter = inventory.legacyNozzleDiameter, diameter.isFinite, diameter > 0 { return [diameter] }
        return Array(Set(inventory.nozzles.filter { $0.isInfoReliable == true && $0.conditionName == "Normal" }.compactMap(\.diameter))).sorted()
    }

    /// Nozzle sizes the printer model has system presets for.
    static func presetSizes(model: String, catalog: ProfileCatalogState) -> [Double] {
        Array(Set(catalog.printers.filter { $0.system == true && $0.printerModel == model && $0.nozzleCount > 0 && $0.nozzleDiameters.count == $0.nozzleCount &&
            Set($0.nozzleDiameters).count == 1 }.compactMap(\.nozzleDiameters.first))).sorted()
    }

    /// A tool changer reports spare hotends too. Retain the project's size
    /// when the connected printer actually has it; ask only if still ambiguous.
    static func preferredSize(reported: [Double], available: [Double], current: StudioPreset?) -> Double? {
        let usable = available.filter { size in reported.contains { abs($0 - size) < 0.0001 } }
        if let diameters = current?.nozzleDiameters, let size = diameters.first,
           !diameters.isEmpty, diameters.allSatisfy({ abs($0 - size) < 0.0001 }),
           usable.contains(where: { abs($0 - size) < 0.0001 }) { return size }
        if let standard = usable.first(where: { abs($0 - 0.4) < 0.0001 }) { return standard }
        return usable.count == 1 ? usable[0] : nil
    }

    /// Choose only the spool's own preset or a generic preset for its type.
    /// An unidentified spool cannot replace a project material.
    static func presets(for inventory: StudioPrinterSyncInventory, catalog: ProfileCatalogState,
                        current: ProfileSelection) -> (selected: [String: String], substitutes: Int) {
        var selected: [String: String] = [:]
        var substitutes = 0
        for (index, slot) in inventory.slots.enumerated() {
            let kept = current.filaments.indices.contains(index) ? current.filaments[index] : nil
            guard let match = StudioPrinterSync.resolve(slot, catalog: catalog, current: kept, fallback: true) else { continue }
            selected[slot.id] = match.preset.name
            if match.kind != .exact { substitutes += 1 }
        }
        return (selected, substitutes)
    }

    /// Which extruders got a nozzle from the report (logical 0 = left).
    static func sides(_ inventory: StudioPrinterSyncInventory, diameter: Double, printer: StudioPreset? = nil) -> Set<Int> {
        if let legacy = inventory.legacyNozzleDiameter, abs(legacy - diameter) < 0.0001 { return [0] }
        return Set(inventory.nozzles.compactMap { nozzle -> Int? in
            guard nozzle.isInfoReliable == true, nozzle.conditionName == "Normal", let id = nozzle.id,
                  let size = nozzle.diameter, abs(size - diameter) < 0.0001 else { return nil }
            let mapping: [Int]
            if let printer, !printer.physicalExtruderMap.isEmpty { mapping = printer.physicalExtruderMap }
            else { mapping = inventory.model == "Bambu Lab H2C" ? [1, 0] : [] }
            let physical = inventory.model == "Bambu Lab H2C" && (0x10...0x1f).contains(id) ? 0 : id
            return mapping.firstIndex(of: physical)
        })
    }

    /// "Synced 6 filaments and both nozzles", plus a note when some spools
    /// use a generic or kept preset.
    static func summary(filaments: Int, nozzleSides: Set<Int>?, substitutes: Int, nozzleCount: Int = 2) -> String {
        var parts: [String] = []
        if filaments > 0 { parts.append(filaments == 1 ? "1 filament" : "\(filaments) filaments") }
        if let nozzleSides, !nozzleSides.isEmpty {
            parts.append(nozzleCount == 1 ? "the nozzle" : nozzleSides.count == 2 ? "both nozzles" : (nozzleSides.contains(0) ? "the left nozzle" : "the right nozzle"))
        }
        var text = parts.isEmpty ? "Synced with the printer" : "Synced " + parts.joined(separator: " and ")
        text += "."
        if substitutes == 1 { text += " 1 spool uses a generic preset." }
        else if substitutes > 1 { text += " \(substitutes) spools use generic presets." }
        return text
    }

    /// Sync on a project that keeps its design: each filament prints from the
    /// nozzle whose side holds its spool (owner, 13 Nov 2026: a white spool on
    /// the left, Filament-Saving chose the right, "does the syncing not do
    /// anything?"). Only on a two-nozzle printer that holds every project
    /// filament, same material and same color, on one side each; nil when
    /// that is not so or nothing would change. Per-nozzle and Convenience
    /// groupings are left alone.
    static func followedRoutes(selection: ProfileSelection, colours: [String], catalog: ProfileCatalogState,
                               inventory: StudioPrinterSyncInventory) -> ProfileSelection? {
        guard selection.filamentMapMode == .automatic || selection.filamentMapMode == .custom,
              catalog.printers.first(where: { $0.name == selection.printer })?.nozzleCount == 2 else { return nil }
        var base = selection
        base.filamentMapMode = .automatic
        guard let bound = StudioProjectSpoolMatcher.matchingRoutes(selection: base, colours: colours, catalog: catalog, inventory: inventory),
              selection.filamentMapMode != .custom || bound.filamentMap != selection.filamentMap,
              StudioProjectSpoolMatcher.project(selection: bound, colours: colours, catalog: catalog, inventory: inventory)
                  .allSatisfy({ $0.slot != nil && $0.exactColour }) else { return nil }
        return bound
    }

    /// Reads the printer's latest report and applies it to the project.
    /// `diameter` answers a previous `.chooseNozzle`.
    @MainActor static func run(model: StudioModel, device: StudioDeviceStore, nozzles: Bool,
                               diameter chosen: Double? = nil, reviewed: Review? = nil) async -> Outcome {
        // A diameter answers the review that displayed that diameter.
        guard chosen == nil || (nozzles && reviewed?.hardware != nil) else {
            return .failed("Review the printer’s nozzle sizes again.")
        }
        do { try reviewed?.validate(model: model, device: device) }
        catch { return .failed(error.localizedDescription) }
        let filamentInventory: StudioPrinterSyncInventory?
        do { filamentInventory = try device.printerSyncInventory(.filaments, catalog: model.catalog) }
        catch StudioPrinterSyncError.stale where nozzles { filamentInventory = nil }
        catch StudioPrinterSyncError.needsConnection { return .needsConnection }
        catch StudioPrinterSyncError.incomplete(let field) where !nozzles {
            return .failed(StudioPrinterSyncError.incomplete(field).localizedDescription)
        }
        catch StudioPrinterSyncError.incomplete(_) { filamentInventory = nil }
        catch { return .failed(error.localizedDescription) }
        let hardwareInventory: StudioPrinterSyncInventory?
        if nozzles {
            do { hardwareInventory = try device.printerSyncInventory(.printer, catalog: model.catalog) }
            catch StudioPrinterSyncError.needsConnection { return .needsConnection }
            catch StudioPrinterSyncError.stale { return .failed("Waiting for a current nozzle report.") }
            catch StudioPrinterSyncError.incomplete(let field) { return .failed(StudioPrinterSyncError.incomplete(field).localizedDescription) }
            catch { return .failed(error.localizedDescription) }
        } else { hardwareInventory = nil }
        if filamentInventory == nil && hardwareInventory == nil { return .needsConnection }
        guard !model.routingState.globalRequiresRepair else {
            return .failed("Check filament grouping in Print setup. Project settings were kept.")
        }

        let checkedContext = Review(model: model, device: device, hardware: hardwareInventory)
        var selectedSyncSlots: [String: String]?
        var current = model.selection
        var catalog = model.catalog
        // Adapting a downloaded design must not replace its orange/black
        // materials with whichever spools happen to occupy AMS slots 1 and 2.
        // Explicit AMS sync remains available once the printer is selected.
        let adaptingProject = model.hasObjects && hardwareInventory.map { inventory in
            catalog.printers.first(where: { $0.name == current.printer })?.printerModel != inventory.model
        } == true
        // Header Sync preserves a design on every tap, including after its
        // first printer conversion. Filament-only AMS Sync keeps its intent.
        let a1Family = hardwareInventory.map { StudioPrinterSyncObservedInventory.a1FamilyModels.contains($0.model) } == true
        let keepProjectDesign = nozzles && (model.hasObjects || a1Family)
        var nozzleSides: Set<Int>?
        var hardwareNotes: [String] = []
        // 1. Nozzles: the printer preset for the reported size and its hotends.
        if let hardwareInventory {
            let reported = sizes(hardwareInventory)
            if !reported.isEmpty {
                let available = presetSizes(model: hardwareInventory.model, catalog: model.catalog)
                let nozzleChoice = NozzleChoice(reported: reported, available: available, review: checkedContext)
                let size: Double
                if let chosen, reported.contains(where: { abs($0 - chosen) < 0.0001 }),
                   available.contains(where: { abs($0 - chosen) < 0.0001 }) { size = chosen }
                else if chosen != nil { return .failed("That nozzle size is no longer reported by the printer. Sync again.") }
                else if let preferred = preferredSize(reported: reported, available: available,
                    current: catalog.printers.first(where: { $0.name == current.printer })) { size = preferred }
                else if available.contains(where: { size in reported.contains { abs($0 - size) < 0.0001 } }) {
                    return .chooseNozzle(nozzleChoice)
                } else { return .failed(StudioPrinterSyncError.noPrinterPreset.localizedDescription) }
                let target: StudioPreset
                do { target = try StudioPrinterSync.targetPrinter(inventory: hardwareInventory, diameter: size, current: current, catalog: model.catalog) }
                catch StudioPrinterSyncError.noPrinterPreset where chosen == nil { return .chooseNozzle(nozzleChoice) }
                catch { return .failed(error.localizedDescription) }
                guard var choices = await model.choices(printer: target.name, process: current.process) else {
                    return .failed(model.error ?? "Compatible presets could not be loaded.")
                }
                let process = StudioProfileChoice.process(for: target.name, current: current.process, previous: model.catalog, choices: choices)
                if process != current.process {
                    guard let refreshed = await model.choices(printer: target.name, process: process) else {
                        return .failed(model.error ?? "Compatible presets could not be loaded.")
                    }
                    choices = refreshed
                }
                do {
                    let proposal = try StudioPrinterSync.hardware(inventory: hardwareInventory, printer: target, current: current,
                                                                 previous: model.catalog, choices: choices)
                    current = proposal.selection; catalog = choices
                    hardwareNotes = proposal.warnings
                    nozzleSides = sides(hardwareInventory, diameter: size, printer: target)
                } catch { return .failed(error.localizedDescription) }
            }
        }
        // 2. AMS filaments, matched to presets for the (possibly new) printer.
        var colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        var filamentCount = 0, substitutes = 0
        if !keepProjectDesign, let filamentInventory, !filamentInventory.slots.isEmpty {
            let picked = presets(for: filamentInventory, catalog: catalog, current: current)
            do {
                if let unresolved = filamentInventory.slots.first(where: { picked.selected[$0.id] == nil }) {
                    return .failed("No compatible preset was found for \(unresolved.label). The project settings were kept.")
                }
                let proposal = try StudioPrinterSync.filaments(inventory: filamentInventory, selected: picked.selected, current: current,
                                                               choices: catalog, currentColors: colors ?? [])
                current = proposal.selection; colors = proposal.colors
                selectedSyncSlots = picked.selected
                filamentCount = filamentInventory.slots.count; substitutes = picked.substitutes
            } catch { return .failed(error.localizedDescription) }
        } else if nozzleSides == nil {
            if keepProjectDesign {
                return .failed("The printer has not reported a usable nozzle size. Project materials and colors were kept.")
            }
            return .failed(StudioPrinterSyncError.noFilaments.localizedDescription)
        }
        // A kept design follows the printer's spools: each filament on its spool's nozzle.
        var followed = false
        if keepProjectDesign, let filamentInventory,
           let bound = followedRoutes(selection: current, colours: colors ?? [], catalog: catalog, inventory: filamentInventory) {
            current = bound; followed = true
        }
        let colourReview: String
        if keepProjectDesign {
            if let filamentInventory {
                colourReview = StudioProjectSpoolMatcher.reviewNotice(StudioProjectSpoolMatcher.project(
                    selection: current, colours: colors ?? [], catalog: catalog, inventory: filamentInventory), compact: true)
            } else { colourReview = "AMS report unavailable. Review project materials and colors before printing." }
        } else { colourReview = "" }
        let hardwareReview = hardwareNotes.isEmpty ? "" :
            (hardwareInventory?.legacyNozzleDiameter != nil ? "Flow uses the preset default." : "Review reported hotends.")
        let review = [hardwareReview, colourReview].filter { !$0.isEmpty }.joined(separator: " ")
        let reviewSuffix = review.isEmpty ? "" : " " + review
        let completed = followed ? "Synced. Each filament prints from the nozzle its spool is on." :
            keepProjectDesign ? "Synced. Project colors kept." :
            summary(filaments: filamentCount, nozzleSides: nozzleSides, substitutes: substitutes,
                    nozzleCount: catalog.printers.first { $0.name == current.printer }?.nozzleCount ?? 1)
        let modelChange = adaptingProject ? hardwareInventory.map { "Project printer: " + $0.model + ". " } ?? "" : ""
        let proposal = StudioPrinterSyncProposal(selection: current, colors: colors, changes: [])
        return await applyReviewed(proposal, model: model, device: device, checkedContext: checkedContext,
            spools: filamentCount > 0 || followed ? filamentInventory : nil, selected: selectedSyncSlots,
            completed: modelChange + completed + reviewSuffix, reviewSuffix: reviewSuffix)
    }

    /// Build the whole draft before Apply. A missing replacement selection
    /// means keep the project's material numbers and colors.
    static func projectProposal(hardware: StudioPrinterSyncProposal?, ams: StudioPrinterSyncInventory?,
                                replacing: [String: String]?, current: ProfileSelection, colors: [String],
                                catalog: ProfileCatalogState) throws -> StudioPrinterSyncProposal {
        var result = hardware ?? .init(selection: current, colors: nil, changes: [])
        if let replacing {
            guard let ams else { throw StudioPrinterSyncError.noFilaments }
            let updated = try StudioPrinterSync.filaments(inventory: ams, selected: replacing, current: result.selection,
                                                           choices: catalog, currentColors: colors)
            result.selection = updated.selection
            result.colors = updated.colors
            result.warnings += updated.warnings
        } else {
            guard hardware != nil else { throw StudioPrinterSyncError.incomplete("printer settings") }
            if let ams, let followed = followedRoutes(selection: result.selection, colours: colors, catalog: catalog, inventory: ams) {
                result.selection = followed
                result.warnings.append("Each matched filament will use its loaded nozzle.")
            }
        }
        return result
    }

    /// The historical action and the visible review share one atomic edit.
    /// Verify both inventories again after the asynchronous preset lookup.
    @MainActor static func applyReviewed(_ proposal: StudioPrinterSyncProposal, model: StudioModel, device: StudioDeviceStore,
        checkedContext: Review, spools: StudioPrinterSyncInventory?, selected selectedSyncSlots: [String: String]?,
        completed: String, reviewSuffix: String = "", isCurrent: @escaping () -> Bool = { true }) async -> Outcome {
        let current = proposal.selection, colors = proposal.colors
        let filamentCount = selectedSyncSlots == nil ? 0 : spools?.slots.count ?? 0
        let adaptingProject = model.hasObjects && checkedContext.hardware.map { hardware in
            model.catalog.printers.first(where: { $0.name == model.selection.printer })?.printerModel != hardware.model
        } == true
        let currentColors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        do {
            try checkedContext.validate(model: model, device: device)
            guard isCurrent(), !model.routingState.globalRequiresRepair else { throw StudioPrinterSyncError.changed }
            if let spools, try device.printerSyncInventory(.filaments, catalog: model.catalog) != spools { throw StudioPrinterSyncError.changed }
        }
        catch { return .failed(error.localizedDescription) }
        if current == model.selection && (colors == nil || colors == currentColors) {
            // Explicit filament Sync can establish the exact current slot origin
            // even when the resulting project settings already match.
            if let selectedSyncSlots, let filamentInventory = spools, let colors {
                model.recordSyncedFilamentOrigin(project: checkedContext.project, selection: current, colors: colors,
                    inventory: filamentInventory, selected: selectedSyncSlots, device: device)
            }
            return .unchanged("Printer setup already matches." + reviewSuffix)
        }
        // 3. One undo step, only if the printer's report is still the same.
        var keptProcessSettings: [String: String]?
        if adaptingProject {
            let edits = await model.presetEdits(for: current)
            let processKeys = Set(edits.edits.filter { $0.filament == nil }.map(\.key))
            let retained = edits.keep.filter { processKeys.contains($0.key) }
            if !retained.isEmpty { keptProcessSettings = retained }
        }
        let applied = await model.selectProfiles(current, expectedRevision: checkedContext.revision,
            materialColors: colors?.count == current.filaments.count ? colors : nil,
            keeping: keptProcessSettings,
            validateContext: {
                guard isCurrent() else { throw StudioPrinterSyncError.changed }
                try checkedContext.validate(model: model, device: device)
                if let spools, try device.printerSyncInventory(.filaments, catalog: model.catalog) != spools { throw StudioPrinterSyncError.changed }
            }, syncedFilamentColorIndices: filamentCount > 0 ? Array(0..<filamentCount) : nil)
        guard applied else { return .failed(model.error ?? "The project couldn't be synced.") }
        if let selectedSyncSlots, let spools, let colors {
            model.recordSyncedFilamentOrigin(project: checkedContext.project, selection: current, colors: colors,
                                             inventory: spools, selected: selectedSyncSlots, device: device)
        }
        return .synced(completed)
    }
}

extension StudioPrinterSyncAction {
    /// Only fields that can change project settings. Neither telemetry timestamps
    /// nor temperature, mileage or job progress are reasons to edit a project.
    struct AutomaticInventory: Equatable {
        let hardware: StudioPrinterSyncInventory
        let spools: StudioPrinterSyncInventory?
        var spoolIssue: String? = nil
    }

    /// Slot addresses help update colors after a refill. This is separate from
    /// print preflight, which always retires changed physical spool evidence.
    struct AutomaticOrigin {
        let project: UUID
        let deviceKey: String
        let filaments: [String]
        let colors: [String]
        let slots: [Int: StudioPrinterSyncSlot]
        let protected: Set<Int>
    }

    struct AutomaticDraft {
        var selection: ProfileSelection
        var colors: [String]
        var slots: [Int: StudioPrinterSyncSlot] = [:]
        var protected: Set<Int> = []
        var changedColors: [Int] = []
        var unmatched = 0

        /// An edited row still occupies its former slot for palette planning.
        /// Never forward these historical addresses as live print evidence.
        func rememberedSlots(previous: AutomaticOrigin?) -> [Int: StudioPrinterSyncSlot] {
            let current = Set(slots.values.map(\.id))
            let retained = previous?.slots.filter { index, slot in
                selection.filaments.indices.contains(index) && !current.contains(slot.id)
            } ?? [:]
            return retained.merging(slots) { _, fresh in fresh }
        }
    }

    @MainActor static func automaticInventory(model: StudioModel, device: StudioDeviceStore) throws -> AutomaticInventory {
        if let upgrade = device.printReviewSnapshot?.firmwareUpgradeState,
           upgrade.forceUpgrade || upgrade.consistencyRequest || upgrade.isUpdating {
            throw StudioPrinterSyncError.incompatible("Printer sync is paused during the firmware update.")
        }
        if let rack = StudioRackPrinter(code: device.printReviewSnapshot?.printerModel) {
            let current = try device.rackPrintFeeds(for: rack, includeCompanionReports: true)
            guard !current.feeds.isEmpty else { throw StudioPrinterSyncError.incomplete("loaded rack hotends") }
            return .init(hardware: .init(kind: .printer, binding: current.binding, model: rack.model, rackFeeds: current.feeds),
                         spools: .init(kind: .filaments, binding: current.binding, model: rack.model,
                                       slots: current.feeds.map(\.spool)))
        }
        var hardware = try device.printerSyncInventory(.printer, catalog: model.catalog)
        hardware.nozzles = hardware.nozzles.map {
            StudioPrinterNozzle(id: $0.id, position: nil, location: nil, diameter: $0.diameter, type: $0.type,
                                status: $0.status.map { $0 & 7 }, filamentID: nil, color: nil, wear: nil)
        }.sorted { ($0.id ?? -1) < ($1.id ?? -1) }
        let spools: StudioPrinterSyncInventory?
        var spoolIssue: String?
        do {
            let current = try device.printerSyncInventory(.filaments, catalog: model.catalog)
            guard current.binding == hardware.binding, current.model == hardware.model else { throw StudioPrinterSyncError.changed }
            spools = current
        } catch StudioPrinterSyncError.stale { spools = nil }
        catch StudioPrinterSyncError.incomplete { spools = nil }
        catch StudioPrinterSyncError.incompatible(let issue) { spools = nil; spoolIssue = issue }
        return .init(hardware: hardware, spools: spools, spoolIssue: spoolIssue)
    }

    static func automaticTargets(hardware: StudioPrinterSyncInventory, current: ProfileSelection,
                                 catalog: ProfileCatalogState) throws -> [StudioPreset] {
        let existing = catalog.printers.first { $0.name == current.printer }
        guard !current.severalSizes else {
            throw StudioPrinterSyncError.incompatible("Your project uses several nozzle sizes. Its hotend assignments were kept.")
        }
        let reported = sizes(hardware) + hardware.rackFeeds.map(\.nozzleDiameter)
        let supported = presetSizes(model: hardware.model, catalog: catalog).filter { diameter in
            reported.contains { abs($0 - diameter) < 0.0001 }
        }
        var ordered: [Double] = []
        if let size = existing?.nozzleDiameters.first,
           existing?.nozzleDiameters.allSatisfy({ abs($0 - size) < 0.0001 }) == true { ordered.append(size) }
        ordered.append(0.4)
        ordered += supported.sorted()
        var seen = Set<Double>()
        let targets = ordered.compactMap { diameter -> StudioPreset? in
            guard let size = supported.first(where: { abs($0 - diameter) < 0.0001 }), seen.insert(size).inserted,
                  let printer = try? StudioPrinterSync.targetPrinter(inventory: hardware, diameter: size,
                                                                    current: current, catalog: catalog) else { return nil }
            if printer.nozzleCount > 1 && hardware.model != "Bambu Lab H2C" {
                guard printer.physicalExtruderMap.count == printer.nozzleCount,
                      printer.physicalExtruderMap.allSatisfy({ id in hardware.nozzles.contains {
                          $0.id == id && $0.isInfoReliable == true && $0.conditionName == "Normal" &&
                              $0.diameter.map { abs($0 - size) < 0.0001 } == true
                      } }) else { return nil }
            }
            return printer
        }
        if targets.isEmpty, let existing, existing.system != true, existing.origin != .project {
            throw StudioPrinterSyncError.incompatible("Your custom printer preset was kept.")
        }
        guard !targets.isEmpty else { throw StudioPrinterSyncError.noPrinterPreset }
        return targets
    }

    /// Native part usage includes the actual painted regions and feature
    /// overrides on every plate. Supplement it like PartPlate::get_extruders
    /// with modifiers, active support/raft routes and layer tool changes.
    /// Unknown usage (including omitted height-range extruders) keeps all rows.
    static func usedProjectRows(parts: Set<Int>?, count: Int, objects: [StudioObject], settings: [String: String],
                                markers: [Int: [StudioLayerMarker]]) -> Set<Int>? {
        guard var used = parts, count > 0 else { return nil }
        let supportFlags = (settings["filament_is_support"] ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces) == "1"
        }
        for object in objects {
            guard object.layerRanges.isEmpty else { return nil }
            let effective = settings.merging(object.ownSettings) { _, value in value }
            for volume in object.volumes {
                if volume.kind == .modifier {
                    if volume.filament > 0 { used.insert(volume.filament) }
                    for key in ["wall_filament", "sparse_infill_filament", "solid_infill_filament"] {
                        guard let id = Int(volume.ownSettings[key] ?? effective[key] ?? "0") else { return nil }
                        if id != 0 { used.insert(id) }
                    }
                } else if volume.kind == .part {
                    // The native layer-marker read omits support-only rows.
                    // Keep these if assigned to a part or potentially painted.
                    for index in supportFlags.indices where supportFlags[index] {
                        if volume.materialPainted != false || (volume.filament > 0 ? volume.filament : object.filament) == index + 1 {
                            used.insert(index + 1)
                        }
                    }
                }
            }
            let support = effective["enable_support"] ?? ""
            if !["0", "false"].contains(support) || effective["raft_layers"].flatMap(Int.init) != 0 {
                for key in ["support_filament", "support_interface_filament"] {
                    guard let id = Int(object.ownSettings[key] ?? "0"), let fallback = Int(settings[key] ?? "0") else { return nil }
                    let active = id == 0 ? fallback : id
                    if active != 0 { used.insert(active) }
                }
            }
        }
        for plate in markers.values {
            for marker in plate where marker.kind == .filamentChange {
                guard let id = marker.filament else { return nil }
                used.insert(id)
            }
        }
        guard !used.isEmpty, used.allSatisfy({ (1...count).contains($0) }) else { return nil }
        return Set(used.map { $0 - 1 })
    }

    @MainActor static func automatic(model: StudioModel, device: StudioDeviceStore, restoring: Bool = false,
                                     restoreOrigin: AutomaticOrigin? = nil,
                                     isCurrent: @escaping () -> Bool) async -> Outcome {
        do {
            guard isCurrent(), !Task.isCancelled else { throw StudioPrinterSyncError.changed }
            let inputs = try automaticInventory(model: model, device: device)
            let review = Review(model: model, device: device, hardware: nil)
            let current = model.selection, catalog = model.catalog
            let colors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode) ?? []
            let untouched = model.isUntouchedPrinterProject
            let previous = (model.automaticPrinterOrigin ?? restoreOrigin).flatMap {
                $0.project == review.project && $0.deviceKey == inputs.hardware.binding.deviceKey ? $0 : nil
            }
            guard !model.routingState.globalRequiresRepair, model.mixedFilaments.isEmpty else {
                return .failed("Your project's manual or mixed filament setup was kept.")
            }
            // selectProfiles clears unsupported local beds in a second undo
            // step. Leave the plate intact and let the owner resolve it first.
            if let plate = model.plateLayout.plates.first(where: {
                guard let bed = $0.settings.bedType else { return false }
                return StudioSidebar.plateUnsupported(bed, printerModel: inputs.hardware.model)
            }), let bed = plate.settings.bedType {
                return .failed("Plate \(plate.index + 1) uses \(bed), which \(inputs.hardware.model) doesn’t support. Change its bed type in Plate settings, then sync again.")
            }
            @MainActor func verify() throws {
                guard isCurrent(), !Task.isCancelled else { throw StudioPrinterSyncError.changed }
                try review.validate(model: model, device: device)
                guard try automaticInventory(model: model, device: device) == inputs else { throw StudioPrinterSyncError.changed }
            }
            var usedRows: Set<Int>?
            if model.hasObjects, inputs.spools?.slots.isEmpty == false {
                let parts = await model.printerSyncPartFilaments()
                try verify()
                usedRows = usedProjectRows(parts: parts, count: current.filaments.count, objects: model.objects,
                                           settings: model.effectiveSettings, markers: model.layerMarkers)
            }
            let explicit = inputs.spools.map { model.currentSyncedFilamentSlots(in: $0, device: device) } ?? [:]
            let candidates = try automaticTargets(hardware: inputs.hardware, current: current, catalog: catalog)
            var problem = StudioPrinterSyncError.noPrinterPreset
            for printer in candidates {
                try verify()
                guard var choices = await model.choices(printer: printer.name, process: current.process) else {
                    throw StudioPrinterSyncError.noPrinterPreset
                }
                try verify()
                let process = StudioProfileChoice.process(for: printer.name, current: current.process,
                                                          previous: catalog, choices: choices)
                if process != current.process {
                    guard !process.isEmpty, let updated = await model.choices(printer: printer.name, process: process) else { continue }
                    choices = updated
                    try verify()
                }
                let draft: AutomaticDraft
                do {
                    draft = try StudioPrinterSync.automaticDraft(inputs: inputs, printer: printer, current: current,
                        colors: colors, previous: catalog, choices: choices, untouched: untouched, origin: previous, explicit: explicit,
                        usedRows: usedRows, remainingBySlotID: StudioAMSPairing.remainingBySlotID(device: device, slots: inputs.spools?.slots ?? []),
                        restoring: restoring)
                } catch let error as StudioPrinterSyncError { problem = error; continue }
                let changed = draft.selection != current || !draft.changedColors.isEmpty
                if changed {
                    let edits = try await model.checkedPrinterPresetEdits(for: draft.selection)
                    guard edits.edits.allSatisfy({ edits.keep[$0.key] != nil }) else {
                        return .failed("The printer settings conflict with a custom edit. Your project was kept.")
                    }
                    try verify()
                    // A different preset can have a different default palette
                    // even when none of the matched RGB values changed.
                    let applyColors = !draft.changedColors.isEmpty || draft.selection.filaments != current.filaments ||
                        draft.selection.printer != current.printer
                    // Empty-plate overwrite uses the whole profiles palette.
                    // The selected-color transaction intentionally refuses to
                    // remove a row from a populated project.
                    let replacing = untouched && draft.colors.count < colors.count
                    let applied = await model.selectProfiles(draft.selection, expectedRevision: review.revision,
                        materialColors: applyColors ? draft.colors : nil,
                        keeping: edits.keep.isEmpty ? nil : edits.keep, validateContext: verify,
                        syncedFilamentColorIndices: replacing || draft.changedColors.isEmpty ? nil : draft.changedColors)
                    guard applied else { return .failed(model.error ?? "The printer or project changed during sync.") }
                }
                // A successful edit advances the project revision. Check the
                // actual committed result before recording any slot preference.
                if model.historyProjectID == review.project, model.selection.filaments == draft.selection.filaments,
                   model.selection.printer == draft.selection.printer, device.activitySessionID == review.session,
                   (try? automaticInventory(model: model, device: device)) == inputs {
                    model.automaticPrinterOrigin = .init(project: review.project, deviceKey: inputs.hardware.binding.deviceKey,
                        filaments: draft.selection.filaments, colors: draft.colors,
                        slots: draft.rememberedSlots(previous: previous), protected: draft.protected)
                    model.recordAutomaticPrinterSlots(project: review.project, selection: model.selection, colors: draft.colors,
                        inventory: inputs.spools, slots: draft.slots, device: device)
                }
                let count = Set(draft.slots.values.map(\.id)).count
                let nozzle = printer.nozzleLabel
                let detail = count > 0 ? " · \(count) AMS \(count == 1 ? "slot" : "slots")" : ""
                let warning = inputs.spoolIssue.map { " " + $0 } ?? (draft.unmatched > 0 ? " Some spools were kept separate from project materials." :
                    inputs.spools == nil ? " Project colors kept while waiting for AMS data." : "")
                let text = inputs.hardware.model + " · " + nozzle + detail + warning
                return changed ? .synced(text) : .unchanged(text)
            }
            throw problem
        } catch StudioPrinterSyncError.needsConnection { return .needsConnection }
        catch { return .failed(error.localizedDescription) }
    }
}
