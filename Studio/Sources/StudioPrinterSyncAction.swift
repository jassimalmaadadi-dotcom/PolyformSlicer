import Foundation

/// One-tap Sync, like desktop Bambu Studio's Sync button: the connected
/// printer's fresh report adapts nozzle setup and suggests loaded materials.
/// Existing designs keep their material indices and colours in one undo step.
/// Explicit filament-only Sync adopts the AMS list. Project only:
/// nothing is ever sent to the printer.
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
    /// An unknown spool needs an explicit choice in the filament Sync review.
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
            catch StudioPrinterSyncError.stale { return .failed("Refresh the printer’s nozzle report, then sync again.") }
            catch StudioPrinterSyncError.incomplete(let field) { return .failed(StudioPrinterSyncError.incomplete(field).localizedDescription) }
            catch { return .failed(error.localizedDescription) }
        } else { hardwareInventory = nil }
        if filamentInventory == nil && hardwareInventory == nil { return .needsConnection }
        guard !model.routingState.globalRequiresRepair else {
            return .failed("Review and repair filament grouping in Print setup before syncing.")
        }

        let checkedContext = Review(model: model, device: device, hardware: hardwareInventory)
        let project = checkedContext.project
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
                    return .failed("Choose a slicing preset for \(unresolved.label) in Sync AMS filaments.")
                }
                let proposal = try StudioPrinterSync.filaments(inventory: filamentInventory, selected: picked.selected, current: current,
                                                               choices: catalog, currentColors: colors ?? [])
                current = proposal.selection; colors = proposal.colors
                selectedSyncSlots = picked.selected
                filamentCount = filamentInventory.slots.count; substitutes = picked.substitutes
            } catch { return .failed(error.localizedDescription) }
        } else if nozzleSides == nil {
            if keepProjectDesign {
                return .failed("The printer has not reported a usable nozzle size. Refresh its report or choose the nozzle setup manually. Project materials and colors were kept.")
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
        let currentColors = model.effectiveSettings["filament_colour"].flatMap(StudioSettingStringVectorCodec.decode)
        do { try checkedContext.validate(model: model, device: device) }
        catch { return .failed(error.localizedDescription) }
        if current == model.selection && (colors == nil || colors == currentColors) {
            // Explicit filament Sync can establish the exact current slot origin
            // even when the resulting project settings already match.
            if !keepProjectDesign, let selectedSyncSlots, let filamentInventory, let colors {
                model.recordSyncedFilamentOrigin(project: project, selection: current, colors: colors,
                    inventory: filamentInventory, selected: selectedSyncSlots, device: device)
            }
            return .unchanged("Printer setup already matches." + reviewSuffix)
        }
        // 3. One undo step, only if the printer's report is still the same.
        let spools = filamentCount > 0 || followed ? filamentInventory : nil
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
                try checkedContext.validate(model: model, device: device)
                if let spools, try device.printerSyncInventory(.filaments, catalog: model.catalog) != spools { throw StudioPrinterSyncError.changed }
            }, syncedFilamentColorIndices: filamentCount > 0 ? Array(0..<filamentCount) : nil)
        guard applied else { return .failed(model.error ?? "The project couldn't be synced.") }
        if let selectedSyncSlots, let spools, let colors {
            model.recordSyncedFilamentOrigin(project: project, selection: current, colors: colors,
                                             inventory: spools, selected: selectedSyncSlots, device: device)
        }
        let completed = followed ? "Synced. Each filament prints from the nozzle its spool is on." :
            keepProjectDesign ? "Synced. Project colors kept." :
            summary(filaments: filamentCount, nozzleSides: nozzleSides, substitutes: substitutes,
                    nozzleCount: catalog.printers.first { $0.name == current.printer }?.nozzleCount ?? 1)
        let modelChange = adaptingProject ? hardwareInventory.map { "Project printer: " + $0.model + ". " } ?? "" : ""
        return .synced(modelChange + completed + reviewSuffix)
    }
}
