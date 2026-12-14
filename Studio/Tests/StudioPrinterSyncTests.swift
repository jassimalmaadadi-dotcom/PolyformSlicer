import XCTest
@testable import Studio

final class StudioPrinterSyncTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private var binding: StudioH2CObservationBinding {
        .init(deviceKey: "SYNC_OFFLINE_FIXTURE", transportSessionID: UUID(), selectionGeneration: 1, connectionGeneration: 1)
    }
    private func receipt(_ seconds: Double) -> StudioH2CObservationReceipt {
        .init(receivedAt: epoch.addingTimeInterval(seconds), receivedUptime: 100 + seconds)
    }
    private func inventory() throws -> StudioH2CObservedInventory {
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioDeviceUIFixture.monitoring.utf8))
        let id = binding
        var state = StudioH2CObservedInventory(binding: id)
        try state.consume(XCTUnwrap(reducer.latestH2CEvent), receipt: receipt(0), binding: id)
        return state
    }
    private func catalog() -> ProfileCatalogState {
        var value = ProfileCatalogState()
        let standard = StudioNozzleFlow(value: 0, label: "Standard", variant: "Direct Drive Standard")
        let high = StudioNozzleFlow(value: 1, label: "High Flow", variant: "Direct Drive High Flow")
        let e3d = StudioNozzleFlow(value: 5, label: "E3D High Flow", variant: "Direct Drive E3D High Flow")
        value.printers = [StudioPreset(name: "Bambu Lab H2C 0.4 nozzle", alias: "", compatible: true, nozzleCount: 2,
            system: true, printerModel: "Bambu Lab H2C", defaultProcess: "0.20mm Standard @BBL H2C", nozzleDiameters: [0.4, 0.4],
            nozzleCapabilities: [.init(logicalExtruder: 1, maximumCount: 1, defaultVolumeType: 0, flows: [standard, high, e3d]),
                                  .init(logicalExtruder: 2, maximumCount: 6, defaultVolumeType: 0, flows: [standard, high])])]
        value.processes = [StudioPreset(name: "0.20mm Standard @BBL H2C", alias: "Standard", compatible: true)]
        value.filaments = [StudioPreset(name: "PLA", alias: "PLA", compatible: true, system: true, filamentType: "PLA", filamentID: "GFA00",
            settingID: "preset-pla", filamentExtruderVariants: ["Direct Drive Standard", "Direct Drive High Flow"]),
            StudioPreset(name: "PETG", alias: "PETG", compatible: true, system: true, filamentType: "PETG", filamentID: "GFG00",
                         filamentExtruderVariants: ["Direct Drive Standard", "Direct Drive High Flow"])]
        return value
    }
    private func current() -> ProfileSelection {
        var value = ProfileSelection(); value.filaments = ["PLA", "PETG"]; value.filamentMap = [1, 2]
        value.filamentVolumeMap = [0, 0]; return value
    }
    private func slot(_ id: Int = 0, filament: String = "GFA00", preset: String = "") -> StudioPrinterSyncSlot {
        .init(amsID: 0, trayID: id, physicalExtruderID: 0, filamentID: filament, presetID: preset, material: "PLA", color: "#FF0000FF")
    }

    func testCatalogRetainsActualFilamentAndSettingIdentities() {
        let result = ProfileCatalogState(["filaments": [["name": "Custom PLA", "compatible": true, "system": false,
            "filament_id": "GFA00", "setting_id": "USER123", "inherits": "PLA"]]])
        XCTAssertEqual(result.filaments.first?.filamentID, "GFA00")
        XCTAssertEqual(result.filaments.first?.settingID, "USER123")
        XCTAssertEqual(result.filaments.first?.inherits, "PLA")
    }
    func testExactSettingsAndBaseFilamentMatchingNeverGuessByMaterialName() {
        var choices = catalog()
        choices.filaments.append(StudioPreset(name: "My PLA", alias: "PLA", compatible: true, system: false,
                                              filamentType: "PLA", filamentID: "GFA00", settingID: "USER123", inherits: "PLA"))
        XCTAssertEqual(StudioPrinterSync.candidates(for: slot(preset: "USER123"), catalog: choices).map(\.name), ["My PLA"])
        XCTAssertEqual(StudioPrinterSync.candidates(for: slot(), catalog: choices).map(\.name), ["PLA"])
        XCTAssertTrue(StudioPrinterSync.candidates(for: slot(filament: "UNKNOWN"), catalog: choices).isEmpty)
        choices.filaments.append(StudioPreset(name: "Another base", alias: "PLA", compatible: true, system: true, filamentType: "PLA", filamentID: "GFA00"))
        XCTAssertEqual(StudioPrinterSync.candidates(for: slot(), catalog: choices).count, 2)
    }
    /// User presets (presets spec batch 1): a spool set from the owner's own
    /// root filament (Bambu Studio "Create filament", ID P…) matches that
    /// preset once it is in Files › Studio › Presets; a copy that inherits
    /// from it shares the ID but is never the match (desktop sync_ams_list).
    func testOwnerRootFilamentPresetMatchesItsSpoolIDAndChildrenDoNot() {
        let state = ProfileCatalogState(["filaments": [
            ["name": "Polymaker PETG PETG @Bambu Lab H2C 0.4 nozzle", "compatible": true, "system": false, "origin": "user",
             "root": true, "used_by": 1, "filament_id": "Paa8e5ea", "filament_type": "PETG", "inherits": "",
             "file": "filament/base/Polymaker PETG PETG @Bambu Lab H2C 0.4 nozzle.json"],
            ["name": "Polymaker PETG Calibrated", "compatible": true, "system": false, "origin": "user", "root": false,
             "filament_id": "Paa8e5ea", "filament_type": "PETG", "inherits": "Polymaker PETG PETG @Bambu Lab H2C 0.4 nozzle"],
            ["name": "Generic PETG @BBL H2C 0.4 nozzle", "compatible": true, "system": true, "origin": "system", "root": false,
             "filament_id": "GFG99", "filament_type": "PETG", "inherits": "Generic PETG @base"]],
            "problems": [["file": "process/bad.json", "type": "process", "reason": "Can't read this file"]]])
        let root = state.filaments[0]
        XCTAssertEqual(root.origin, .user)
        XCTAssertTrue(root.isRoot)
        XCTAssertEqual(root.usedBy, 1)
        XCTAssertEqual(root.file, "filament/base/Polymaker PETG PETG @Bambu Lab H2C 0.4 nozzle.json")
        XCTAssertEqual(root.originTitle, "User presets")
        XCTAssertEqual(state.filaments[2].originTitle, "System presets")
        XCTAssertEqual(state.problems, [StudioPresetProblem(file: "process/bad.json", type: "process", reason: "Can't read this file")])
        var spool = slot(filament: "Paa8e5ea"); spool.material = "PETG"
        XCTAssertEqual(StudioPrinterSync.candidates(for: spool, catalog: state).map(\.name),
                       ["Polymaker PETG PETG @Bambu Lab H2C 0.4 nozzle"])
        XCTAssertEqual(StudioPresetOrigin(nil, system: false), .user, "Older engines without origin still group by the system flag")
        XCTAssertEqual(StudioPresetOrigin("default", system: false), .other)
    }

    /// Desktop setting_id_to_type: a known system filament ID wins over the
    /// reported tray_type, and an exact ID match isn't filtered by type.
    func testKnownSystemIDWinsOverReportedTrayType() {
        var reported = slot(); reported.material = "PETG"
        XCTAssertEqual(StudioPrinterSync.candidates(for: reported, catalog: catalog()).map(\.name), ["PLA"])
        XCTAssertEqual(StudioPrinterSync.trayType(of: reported, catalog: catalog()), "PLA")
        var unknown = slot(filament: "Paa8e5ea"); unknown.material = "PETG"
        XCTAssertEqual(StudioPrinterSync.trayType(of: unknown, catalog: catalog()), "PETG", "Unknown IDs keep the reported type")
    }

    private func genericCatalog() -> ProfileCatalogState {
        var value = catalog()
        let variants = ["Direct Drive Standard", "Direct Drive High Flow"]
        value.filaments += [
            StudioPreset(name: "Generic PETG @BBL H2C 0.4 nozzle", alias: "Generic PETG", compatible: true, system: true,
                         filamentType: "PETG", filamentID: "GFG99", filamentExtruderVariants: variants),
            StudioPreset(name: "Generic PETG HF @BBL H2C 0.4 nozzle", alias: "Generic PETG HF", compatible: true, system: true,
                         filamentType: "PETG", filamentID: "GFG98", filamentExtruderVariants: variants),
            StudioPreset(name: "Generic PETG-CF @BBL H2C", alias: "Generic PETG-CF", compatible: true, system: true,
                         filamentType: "PETG-CF", filamentID: "GFG97", filamentExtruderVariants: variants),
            StudioPreset(name: "Generic PETG @BBL H2C 0.2 nozzle", alias: "Generic PETG", compatible: false, system: true,
                         filamentType: "PETG", filamentID: "GFG99")]
        return value
    }

    /// The owner's real H2C report: AMS HT PETG set from a custom preset
    /// ("Paa8e5ea", no setting_id). Desktop sync_ams_list uses Generic PETG.
    func testOwnerCustomPETGSpoolFallsBackToGenericPETGWithNote() throws {
        let result = try inventory().syncInventory(kind: .filaments, model: "Bambu Lab H2C", now: receipt(0))
        let ht = try XCTUnwrap(result.slots.first { $0.amsID == 128 })
        XCTAssertEqual(ht.filamentID, "Paa8e5ea")
        XCTAssertEqual(ht.presetID, "")
        XCTAssertEqual(ht.material, "PETG")
        let choices = genericCatalog()
        XCTAssertTrue(StudioPrinterSync.candidates(for: ht, catalog: choices).isEmpty, "No exact preset exists")
        let match = try XCTUnwrap(StudioPrinterSync.resolve(ht, catalog: choices, current: "PLA", fallback: true))
        XCTAssertEqual(match.preset.name, "Generic PETG @BBL H2C 0.4 nozzle", "Never PETG HF, PETG-CF or an incompatible nozzle")
        XCTAssertEqual(match.kind, .generic)
        XCTAssertEqual(match.note, "Polyform Slicer doesn't have this spool's preset, so it uses Generic PETG.")
        // Sidebar badge and filament menu use the same answer.
        XCTAssertEqual(StudioPrinterSync.presets(for: ht, catalog: choices).map(\.name), ["Generic PETG @BBL H2C 0.4 nozzle"])
        // The reviewed proposal accepts it.
        let source = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [ht])
        let proposal = try StudioPrinterSync.filaments(inventory: source, selected: [ht.id: match.preset.name], current: current(),
                                                       choices: choices, currentColors: ["#00FF00", "#0000FF"])
        XCTAssertEqual(proposal.selection.filaments.first, "Generic PETG @BBL H2C 0.4 nozzle")
    }

    func testUnknownMaterialCannotReplaceTheProjectPreset() {
        var unknown = slot(filament: "Pdeadbee"); unknown.material = "NEWTYPE"
        let choices = genericCatalog()
        XCTAssertNil(StudioPrinterSync.resolve(unknown, catalog: choices), "No generic and nothing to keep")
        XCTAssertNil(StudioPrinterSync.resolve(unknown, catalog: choices, current: "PETG", fallback: true))
        XCTAssertNil(StudioPrinterSync.resolve(unknown, catalog: choices, current: "Not in catalog", fallback: true))
        let source = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [unknown])
        let picked = StudioPrinterSyncAction.presets(for: source, catalog: choices, current: current())
        XCTAssertNil(picked.selected[unknown.id])
        XCTAssertThrowsError(try StudioPrinterSync.filaments(inventory: source, selected: picked.selected, current: current(),
            choices: choices, currentColors: ["#00FF00", "#0000FF"])) { error in
            XCTAssertEqual(error.localizedDescription, "No compatible preset was found for \(unknown.label). The project settings were kept.")
        }
        // An exact match never needs a note, and keeps the project's choice among equals.
        let exact = StudioPrinterSync.resolve(slot(), catalog: choices, current: "PLA")
        XCTAssertEqual(exact?.kind, .exact); XCTAssertNil(exact?.note)
    }

    /// Support filaments: the preset's device tray_type (get_filament_type).
    func testSupportFilamentsCompareByTrayType() throws {
        var value = catalog()
        var support = StudioPreset(name: "Support for PLA @BBL H2C", alias: "Support for PLA", compatible: true, system: true,
                                   filamentType: "PLA", filamentID: "GFS00")
        support.device["tray_type"] = "PLA-S"
        support.filamentExtruderVariants = ["Direct Drive Standard"]
        value.filaments.append(support)
        var spool = slot(filament: "GFS00"); spool.material = "PLA"
        XCTAssertEqual(StudioPrinterSync.trayType(of: spool, catalog: value), "PLA-S")
        XCTAssertEqual(support.matchTrayType, "PLA-S")
        XCTAssertEqual(StudioPrinterSync.verifiedTrayType(of: spool, catalog: value), "PLA-S")
        var material = current()
        material.filaments[1] = support.name
        let mapped = try mappedPalette(material, colors: ["#FF0000", "#220000"], spools: [spool], choices: value)
        XCTAssertEqual(mapped.slots, [1: spool])
        XCTAssertEqual(mapped.slots[1]?.material, "PLA", "Keep the original feed evidence")
        XCTAssertEqual(mapped.colors, ["#FF0000", "#FF0000"])
        var conflicting = spool
        conflicting.material = "ABS"
        XCTAssertNil(StudioPrinterSync.verifiedTrayType(of: conflicting, catalog: value))
        let blocked = try mappedPalette(material, colors: mapped.colors, spools: [conflicting], choices: value)
        XCTAssertTrue(blocked.slots.isEmpty)
        XCTAssertEqual(value.filaments[0].matchTrayType, "PLA", "Without a device tray_type the filament type stands")

        func print(_ material: String) -> StudioBridgePrintFilament {
            StudioBridgePrintFilament(index: 0, presetName: "x", material: material, filamentID: "", color: "#FFFFFF", extruder: 1, slot: nil)
        }
        let plain = StudioBridgePrintSlot(amsID: 0, slotID: 0, material: "PLA", color: "#FFFFFF", filamentID: "GFA00", extruder: 1)
        let supportSlot = StudioBridgePrintSlot(amsID: 0, slotID: 1, material: "PLA-S", color: "#000000", filamentID: "GFS00", extruder: 1)
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([print("PLA-S")], slots: [plain, supportSlot]).first?.slot, supportSlot)
        XCTAssertNil(StudioBridgePrintPlan.autoMap([print("PLA-S")], slots: [plain]).first?.slot,
                     "Support for PLA never auto-maps onto a plain PLA spool")
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([print("PLA")], slots: [supportSlot, plain]).first?.slot, plain)
    }

    /// The slot editor's label and the AMS drying defaults use the same chain
    /// on the printer's own filament list.
    func testSlotEditorAndDryingUseTheSameResolver() {
        let petg = StudioFilamentChoice(filamentID: "GFG99", settingID: "GFSG99", name: "Generic PETG", vendor: "Generic", type: "PETG",
                                        temperatureMin: 230, temperatureMax: 260, dryingTemperatures: [65, 65], dryingHours: [8, 8])
        let pla = StudioFilamentChoice(filamentID: "GFL99", settingID: "GFSL99", name: "Generic PLA", vendor: "Generic", type: "PLA",
                                       temperatureMin: 190, temperatureMax: 230, dryingTemperatures: [55, 55], dryingHours: [8, 8])
        let owner = StudioFilamentMatcher.resolve(filamentID: "Paa8e5ea", presetID: "", reportedType: "PETG", presets: [pla, petg])
        XCTAssertEqual(owner?.preset.name, "Generic PETG")
        XCTAssertEqual(owner?.preset.dryingDefaults(typeCode: 4)?.temperature, 65, "A custom PETG spool dries as PETG, not PLA")
        let exact = StudioFilamentMatcher.resolve(filamentID: "GFL99", presetID: "", reportedType: "PETG", presets: [pla, petg])
        XCTAssertEqual(exact?.preset.name, "Generic PLA"); XCTAssertEqual(exact?.kind, .exact)
        XCTAssertNil(StudioFilamentMatcher.resolve(filamentID: "", presetID: "", reportedType: "TPU", presets: [pla, petg]))
    }
    func testManualSelectionSurvivesSameSpoolRefreshButNotAnotherSpoolOrSession() {
        let original = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot()])
        let selected = [slot().id: "PETG"] // An explicit manual choice, never an automatic ID match.
        XCTAssertEqual(StudioPrinterSync.retainedSelections(previous: original, current: original, selected: selected, catalog: catalog()), selected)
        var changed = original; changed.slots[0].filamentID = "GFG00"
        XCTAssertTrue(StudioPrinterSync.retainedSelections(previous: original, current: changed, selected: selected, catalog: catalog()).isEmpty)
        changed = original
        changed = .init(kind: changed.kind, binding: binding, model: changed.model, slots: changed.slots)
        XCTAssertTrue(StudioPrinterSync.retainedSelections(previous: original, current: changed, selected: selected, catalog: catalog()).isEmpty)
        var choices = catalog(); choices.filaments.removeAll { $0.name == "PETG" }
        XCTAssertTrue(StudioPrinterSync.retainedSelections(previous: original, current: original, selected: selected, catalog: choices).isEmpty)
    }
    func testHardwareSyncCannotSilentlyReplaceCustomPrinterPreset() {
        var choices = catalog()
        var custom = choices.printers[0]; custom = StudioPreset(name: "My H2C", alias: "", compatible: true, nozzleCount: custom.nozzleCount,
            system: false, printerModel: custom.printerModel, nozzleDiameters: custom.nozzleDiameters,
            nozzleCapabilities: custom.nozzleCapabilities, origin: .user)
        choices.printers.append(custom)
        var setup = current(); setup.printer = custom.name
        let source = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: "Bambu Lab H2C")
        XCTAssertThrowsError(try StudioPrinterSync.targetPrinter(inventory: source, diameter: 0.4, current: setup, catalog: choices))
        XCTAssertEqual(setup.printer, "My H2C")
    }

    private func importedA1Printer(diameters: [Double] = [0.4]) -> StudioPreset {
        StudioPreset(name: "Imported A1 mini", alias: "A1 mini", compatible: true, nozzleCount: 1,
                     system: false, printerModel: "Bambu Lab A1 mini", nozzleDiameters: diameters, origin: .project)
    }

    func testMixedReportedSizesPreserveImportedProjectsUniformSize() {
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.4, 0.6], available: [0.2, 0.4, 0.6],
                                                            current: importedA1Printer()), 0.4)
    }

    func testOnlySupportedReportedSizeIsSelectedWithoutCurrentPreference() {
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.4, 0.6], available: [0.4], current: nil), 0.4)
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.4], available: [0.2, 0.4],
                                                            current: importedA1Printer(diameters: [0.6])), 0.4)
    }

    func testAmbiguousOrUnsupportedSizesAreNeverAssumed() {
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.4, 0.6], available: [0.2, 0.4], current: nil), 0.4)
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.4], available: [0.2, 0.4],
                                                          current: importedA1Printer(diameters: [0.6])), 0.4)
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.4], available: [0.2, 0.4],
                                                          current: importedA1Printer(diameters: [0.2, 0.4])), 0.4)
        XCTAssertNil(StudioPrinterSyncAction.preferredSize(reported: [0.6], available: [0.2, 0.4], current: importedA1Printer()))
        XCTAssertNil(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.6], available: [0.2, 0.6], current: importedA1Printer()))
        XCTAssertEqual(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.4], available: [0.2, 0.4],
                                                          current: importedA1Printer(diameters: [0.2])), 0.2)
    }

    func testImportedProjectPrinterCanAdaptDespiteNonSystemFlag() throws {
        var choices = catalog()
        let imported = importedA1Printer(); choices.printers.append(imported)
        var setup = current(); setup.printer = imported.name
        let source = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: "Bambu Lab H2C")
        let target = try StudioPrinterSync.targetPrinter(inventory: source, diameter: 0.4, current: setup, catalog: choices)
        XCTAssertEqual(imported.system, false); XCTAssertEqual(imported.origin, .project)
        XCTAssertEqual(target.name, choices.printers[0].name)
        XCTAssertEqual(setup.printer, imported.name, "Building a proposal must not mutate the imported selection.")
    }

    func testImportedA1RoutesAdaptToReportedRightOnlyH2CWithoutChangingMaterialIndices() throws {
        let choices = catalog(), imported = importedA1Printer()
        var previous = choices; previous.printers.append(imported)
        var setup = current(); setup.printer = imported.name; setup.process = "Imported A1 process"
        setup.filamentMapMode = .custom; setup.filamentMap = [1, 1]; setup.filamentVolumeMap = [0, 0]
        setup.nozzleVolumeTypes = [0]; setup.nozzleConfiguration = [[.init(volumeType: 0, count: 1)]]
        let source = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: "Bambu Lab H2C", nozzles: [
            .init(id: 0, position: nil, location: nil, diameter: 0.4, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil)])
        let result = try StudioPrinterSync.hardware(inventory: source, printer: choices.printers[0], current: setup,
                                                   previous: previous, choices: choices)
        XCTAssertEqual(result.selection.printer, choices.printers[0].name)
        XCTAssertEqual(result.selection.process, choices.printers[0].defaultProcess)
        XCTAssertEqual(result.selection.filaments, setup.filaments, "Material indices used by objects and paint must remain stable.")
        XCTAssertEqual(result.selection.filaments.count, 2)
        XCTAssertEqual(result.selection.filamentMapMode, .automatic)
        XCTAssertEqual(result.selection.filamentMap, [2, 2]); XCTAssertEqual(result.selection.filamentVolumeMap, [0, 0])
        XCTAssertEqual(result.selection.nozzleConfiguration, [[.init(volumeType: 0, count: 0)], [.init(volumeType: 0, count: 1)]])
        XCTAssertEqual(result.selection.bedType, setup.bedType); XCTAssertNil(result.colors)
        XCTAssertEqual(setup.filamentMap, [1, 1])
    }

    func testSameModelHardwareSyncPreservesIndividualNozzleGrouping() throws {
        let choices = catalog()
        var setup = current(); setup.filamentMapMode = .customNozzles
        setup.filamentMap = [2, 2]; setup.filamentVolumeMap = [0, 0]; setup.filamentNozzleMap = [7, 9]
        let source = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: "Bambu Lab H2C", nozzles: [1, 0, 16].map {
            .init(id: $0, position: nil, location: nil, diameter: 0.4, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil)
        })
        let result = try StudioPrinterSync.hardware(inventory: source, printer: choices.printers[0], current: setup,
                                                   previous: choices, choices: choices)
        XCTAssertEqual(result.selection.filaments, setup.filaments)
        XCTAssertTrue(result.selection.hasSameRouting(as: setup), "A same-model sync must retain the owner's custom groups.")
        XCTAssertEqual(result.selection.nozzleConfiguration[1], [.init(volumeType: 0, count: 2)])
    }
    func testFreshAMSProjectionExcludesConfiguredButAbsentSpoolsAndUsesPhysicalBinding() throws {
        let result = try inventory().syncInventory(kind: .filaments, model: "Bambu Lab H2C", now: receipt(0))
        XCTAssertEqual(result.slots.map(\.trayID), [0, 2, 3, 0])
        XCTAssertEqual(result.slots.map(\.amsID), [0, 0, 0, 128])
        XCTAssertEqual(result.slots.first?.logicalExtruder, 2)
        XCTAssertEqual(result.slots.first?.color, "#218959FF")
        XCTAssertEqual(result.slots.first?.filamentID, "GFA00")
    }
    func testUnrelatedProgressCannotRenewSyncInventoryAndClockRollbackFails() throws {
        var state = try inventory()
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioDeviceUIFixture.monitoring.utf8))
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":55}}"#.utf8))
        try state.consume(XCTUnwrap(reducer.latestH2CEvent), receipt: receipt(29), binding: XCTUnwrap(state.binding))
        XCTAssertNoThrow(try state.syncInventory(kind: .filaments, model: "Bambu Lab H2C", now: receipt(30)))
        XCTAssertThrowsError(try state.syncInventory(kind: .filaments, model: "Bambu Lab H2C", now: receipt(30.1)))
        XCTAssertThrowsError(try state.syncInventory(kind: .printer, model: "Bambu Lab H2C", now: receipt(-1)))
    }
    func testPartialAMSReportCannotBorrowPreviousPresenceOrTrays() throws {
        var state = try inventory()
        var reducer = StudioPrinterTelemetryReducer()
        _ = try reducer.consume(Data(StudioDeviceUIFixture.monitoring.utf8))
        _ = try reducer.consume(Data(#"{"print":{"command":"push_status","msg":1,"ams":{"humidity":2}}}"#.utf8))
        try state.consume(XCTUnwrap(reducer.latestH2CEvent), receipt: receipt(1), binding: XCTUnwrap(state.binding))
        XCTAssertThrowsError(try state.syncInventory(kind: .filaments, model: "Bambu Lab H2C", now: receipt(1)))
    }
    func testUnsupportedModelAndRetiredSessionDoNotProduceSyncData() throws {
        var state = try inventory()
        XCTAssertThrowsError(try state.syncInventory(kind: .printer, model: "Future printer", now: receipt(0)))
        try state.retire()
        XCTAssertThrowsError(try state.syncInventory(kind: .filaments, model: "Bambu Lab H2C", now: receipt(0)))
    }
    func testHardwareSyncCountsMountedAndRackNozzlesAndUsesReservedFlowGap() throws {
        let id = binding
        let physical: [StudioPrinterNozzle] = [
            .init(id: 1, position: nil, location: nil, diameter: 0.4, type: "HB01", status: 0, filamentID: nil, color: nil, wear: nil),
            .init(id: 0, position: nil, location: nil, diameter: 0.4, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil),
            .init(id: 16, position: nil, location: nil, diameter: 0.4, type: "HH01", status: 0, filamentID: nil, color: nil, wear: nil),
            .init(id: 17, position: nil, location: nil, diameter: 0.4, type: "HS01", status: 0, filamentID: nil, color: nil, wear: nil)]
        let source = StudioPrinterSyncInventory(kind: .printer, binding: id, model: "Bambu Lab H2C", nozzles: physical)
        let choices = catalog()
        let result = try StudioPrinterSync.hardware(inventory: source, printer: choices.printers[0], current: current(), previous: choices, choices: choices)
        XCTAssertEqual(result.selection.nozzleVolumeTypes, [5, 2])
        XCTAssertEqual(result.selection.nozzleConfiguration[0], [.init(volumeType: 5, count: 1)])
        XCTAssertEqual(result.selection.nozzleConfiguration[1], [.init(volumeType: 0, count: 2), .init(volumeType: 1, count: 1)])
        XCTAssertNil(result.colors)
        XCTAssertEqual(result.selection.filaments, current().filaments)
    }
    func testUnifiedReviewReplacesOnlyExplicitSlotsAndPreservesOtherMaterials() throws {
        let choices = catalog(), original = current(), colors = ["#00FF00", "#0000FF"]
        let source = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot()])
        let hardware = StudioPrinterSyncProposal(selection: original, colors: nil, changes: ["Nozzles"], warnings: ["Review flow"])
        let kept = try StudioPrinterSyncAction.projectProposal(hardware: hardware, ams: source, replacing: nil,
            current: original, colors: colors, catalog: choices)
        XCTAssertNil(kept.colors)
        XCTAssertEqual(kept.selection.filaments, original.filaments)
        let combined = try StudioPrinterSyncAction.projectProposal(hardware: hardware, ams: source,
            replacing: [slot().id: "PLA"], current: original, colors: colors, catalog: choices)
        XCTAssertEqual(combined.colors, ["#FF0000", "#0000FF"])
        XCTAssertEqual(combined.selection.filaments, original.filaments)
        XCTAssertEqual(combined.selection.filamentMap, original.filamentMap)
        XCTAssertEqual(combined.changes, hardware.changes)
        XCTAssertTrue(combined.warnings.contains("Review flow"))
        XCTAssertThrowsError(try StudioPrinterSyncAction.projectProposal(hardware: hardware, ams: source, replacing: [:],
            current: original, colors: colors, catalog: choices))
        XCTAssertThrowsError(try StudioPrinterSyncAction.projectProposal(hardware: hardware, ams: nil, replacing: [:],
            current: original, colors: colors, catalog: choices))
    }

    func testAbsentCurrentSizeNeedsAnExplicitChoiceOfSupportedInstalledSizes() {
        let choices = catalog()
        XCTAssertNil(StudioPrinterSyncAction.preferredSize(reported: [0.2, 0.6], available: [0.2, 0.4, 0.6],
                                                           current: choices.printers.first))
    }

    func testAMSProposalKeepsAdditionalProjectMaterialsAndExistingGrouping() throws {
        let choices = catalog()
        let source = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot()])
        let result = try StudioPrinterSync.filaments(inventory: source, selected: [slot().id: "PLA"], current: current(),
            choices: choices, currentColors: ["#00FF00", "#0000FF"])
        XCTAssertEqual(result.selection, current())
        XCTAssertEqual(result.colors, ["#FF0000", "#0000FF"])
        XCTAssertFalse(result.warnings.isEmpty)
    }
    func testEmptyUnknownAndMalformedSyncNeverChangeProjectMaterials() {
        let choices = catalog()
        let empty = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C")
        XCTAssertThrowsError(try StudioPrinterSync.filaments(inventory: empty, selected: [:], current: current(), choices: choices, currentColors: []))
        var source = empty; source.slots = [slot()]
        XCTAssertThrowsError(try StudioPrinterSync.filaments(inventory: source, selected: [:], current: current(), choices: choices, currentColors: ["#00FF00", "#0000FF"]))
        XCTAssertThrowsError(try StudioPrinterSync.filaments(inventory: source, selected: [slot().id: "PLA"], current: current(), choices: choices, currentColors: ["broken", "#0000FF"]))
        XCTAssertEqual(current().filaments, ["PLA", "PETG"])
    }
    func testAdditionalAMSFilamentUsesCorrectExtruderAndCannotInventIndividualGroup() throws {
        var setup = current(); setup.filaments = ["PLA"]; setup.filamentMap = [1]; setup.filamentVolumeMap = [0]
        let source = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot(), slot(1)])
        let result = try StudioPrinterSync.filaments(inventory: source, selected: [slot().id: "PLA", slot(1).id: "PLA"], current: setup,
            choices: catalog(), currentColors: ["#FFFFFF"])
        XCTAssertEqual(result.selection.filamentMap, [1, 2])
        XCTAssertEqual(result.selection.filamentVolumeMap, [0, 0])
        setup.filamentMapMode = .customNozzles
        XCTAssertThrowsError(try StudioPrinterSync.filaments(inventory: source, selected: [slot().id: "PLA", slot(1).id: "PLA"], current: setup,
                                                           choices: catalog(), currentColors: ["#FFFFFF"]))
    }
}

extension StudioPrinterSyncTests {
    private func matchingFilament(_ index: Int = 0, colour: String = "#FF0000", id: String = "file-id") -> StudioBridgePrintFilament {
        .init(index: index, presetName: "File PLA", material: "PLA", filamentID: id, color: colour, extruder: 2, slot: nil)
    }
    private func matchingSlot(_ tray: Int, colour: String, id: String = "file-id", material: String = "PLA", side: Int = 2) -> StudioBridgePrintSlot {
        .init(amsID: 0, slotID: tray, material: material, color: colour, filamentID: id, extruder: side)
    }

    func testProjectColourMappingIsIndependentOfReversedAMSOrder() {
        let red = matchingSlot(3, colour: "#FF0000FF"), green = matchingSlot(0, colour: "#00FF00")
        let filaments = [matchingFilament(), matchingFilament(1, colour: "#00ff00")]
        let forward = StudioBridgePrintPlan.autoMap(filaments, slots: [red, green])
        let reversed = StudioBridgePrintPlan.autoMap(filaments, slots: [green, red])
        XCTAssertEqual(forward.map(\.slot), [red, green]); XCTAssertEqual(reversed.map(\.slot), [red, green])
        XCTAssertEqual(forward.map(\.index), [0, 1]); XCTAssertEqual(forward.map(\.color), filaments.map(\.color))
    }

    func testExactProjectColourBeatsSameIDOfAnotherColour() {
        let wrong = matchingSlot(0, colour: "#0000FF"), exact = matchingSlot(1, colour: "#FF0000", id: "different-id")
        let result = StudioProjectSpoolMatcher.match(matchingFilament(), slots: [wrong, exact])
        XCTAssertEqual(result.slot, exact); XCTAssertTrue(result.exactColour)
        XCTAssertTrue(StudioProjectSpoolMatcher.reviewNotice([result]).isEmpty)
    }

    func testExactProjectColourCanReuseTrayInsteadOfUnusedWrongColour() {
        let exact = matchingSlot(0, colour: "#FF0000"), wrong = matchingSlot(1, colour: "#00FF00")
        let mapped = StudioBridgePrintPlan.autoMap([matchingFilament(), matchingFilament(1)], slots: [wrong, exact])
        XCTAssertEqual(mapped.map(\.slot), [exact, exact])
    }

    func testMissingCompatibleMaterialOrSideStaysUnmatchedWithReviewNotice() {
        let slots = [matchingSlot(0, colour: "#FF0000", material: "PETG"), matchingSlot(1, colour: "#FF0000", side: 1)]
        let result = StudioProjectSpoolMatcher.match(matchingFilament(), slots: slots)
        XCTAssertNil(result.slot); XCTAssertFalse(result.exactColour)
        XCTAssertTrue(StudioProjectSpoolMatcher.reviewNotice([result]).contains("No compatible loaded material"))
    }

    func testEqualMatchesUseStablePhysicalSlotOrder() {
        let lower = matchingSlot(0, colour: "#FF0000"), higher = matchingSlot(3, colour: "#FF0000")
        XCTAssertEqual(StudioProjectSpoolMatcher.match(matchingFilament(), slots: [higher, lower]).slot, lower)
        XCTAssertEqual(StudioProjectSpoolMatcher.match(matchingFilament(), slots: [lower, higher]).slot, lower)
    }

    func testPrintKeepsTheSyncedSlotWhenAnIdenticalSpoolHasALowerTrayNumber() {
        let lower = matchingSlot(0, colour: "#FF0000")
        let synced = matchingSlot(3, colour: "#FF0000")
        let used = matchingFilament(1)
        let mapped = StudioBridgePrintPlan.autoMap([used], slots: [lower, synced], syncedSlots: [1: synced])
        XCTAssertEqual(mapped.first?.slot, synced)
        let arrays = StudioBridgePrintPlan.mappingArrays(projectFilamentCount: 2, used: mapped)
        XCTAssertEqual(arrays.v0, [-1, 3])
        XCTAssertEqual(arrays.v1, [["ams_id": 255, "slot_id": 255], ["ams_id": 0, "slot_id": 3]])
    }

    func testPrintManualChoiceBeatsSyncedDefaultOnlyWhileTheSlotAndFilamentStillMatch() {
        let synced = matchingSlot(1, colour: "#FF0000")
        let chosen = matchingSlot(3, colour: "#0000FF")
        let swapped = matchingSlot(3, colour: "#0000FF", id: "replacement-spool")
        var manual = matchingFilament()
        manual.slot = chosen
        let filament = matchingFilament()
        let liveSlots = [synced, chosen]
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([filament], slots: liveSlots, syncedSlots: [0: synced],
                                                      manualChoices: [0: manual]).first?.slot, manual.slot)
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([filament], slots: [synced, swapped], syncedSlots: [0: synced],
                                                      manualChoices: [0: manual]).first?.slot, synced)
        XCTAssertEqual(StudioBridgePrintPlan.autoMap([matchingFilament(id: "other-preset-id")], slots: liveSlots,
                                                      syncedSlots: [0: synced], manualChoices: [0: manual]).first?.slot, synced)
    }

    func testRackMappingKeepsLaterManualAndClearedAssignments() {
        let preferred = matchingSlot(0, colour: "#FF0000")
        let fallback = matchingSlot(1, colour: "#EE1100")
        let first = matchingFilament()
        var second = matchingFilament(1)
        second.slot = preferred
        let result = StudioBridgePrintPlan.autoMap([first, matchingFilament(1)], slots: [preferred, fallback],
                                                  manualChoices: [1: second], uniqueSlots: true)
        XCTAssertEqual(result.map(\.slot), [fallback, preferred])
        let cleared = StudioBridgePrintPlan.autoMap([first, matchingFilament(1)], slots: [preferred, fallback],
                                                   manualChoices: [0: first, 1: second], uniqueSlots: true)
        XCTAssertEqual(cleared.map(\.slot), [nil, preferred])
    }

    func testSyncedSlotCannotOverrideTheCompletedNozzleSideOrExactColour() {
        let exact = matchingSlot(0, colour: "#FF0000")
        let otherSide = matchingSlot(1, colour: "#FF0000", side: 1)
        let otherColour = matchingSlot(2, colour: "#FFEE00")
        let updatedSlot = matchingSlot(3, colour: "#FF0000", id: "replacement-spool")
        let staleSyncedSlot = matchingSlot(3, colour: "#FF0000")
        let slots = [exact, otherSide, otherColour, updatedSlot]
        for preference in [otherSide, otherColour, staleSyncedSlot] {
            let mapped = StudioBridgePrintPlan.autoMap([matchingFilament()], slots: slots, syncedSlots: [0: preference])
            XCTAssertEqual(mapped.first?.slot, exact)
        }
    }

    func testCompatibleColourFallbackIsExplicitAndNeverClaimsExact() {
        let fallback = matchingSlot(0, colour: "#EE0000")
        let result = StudioProjectSpoolMatcher.match(matchingFilament(), slots: [fallback])
        XCTAssertEqual(result.slot, fallback); XCTAssertFalse(result.exactColour)
        XCTAssertTrue(StudioProjectSpoolMatcher.reviewNotice([result]).contains("Exact project color not loaded"))
        let unknown = StudioProjectSpoolMatcher.match(matchingFilament(colour: "bad"), slots: [fallback])
        XCTAssertFalse(unknown.exactColour)
        XCTAssertFalse(StudioProjectSpoolMatcher.reviewNotice([unknown]).isEmpty)
    }

    func testProjectSpoolSuggestionsRequireTheConnectedPrinterModel() {
        var setup = current(); setup.filaments = ["PLA"]; setup.filamentMap = [1]; setup.filamentVolumeMap = [0]
        let other = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab A1 mini", slots: [slot()])
        XCTAssertFalse(StudioProjectSpoolMatcher.printerMatches(selection: setup, catalog: catalog(), inventory: other))
        XCTAssertTrue(StudioProjectSpoolMatcher.project(selection: setup, colours: ["#FF0000"], catalog: catalog(), inventory: other).isEmpty)
        let matching = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot()])
        XCTAssertTrue(StudioProjectSpoolMatcher.printerMatches(selection: setup, catalog: catalog(), inventory: matching))
        XCTAssertNotNil(StudioProjectSpoolMatcher.project(selection: setup, colours: ["#FF0000"], catalog: catalog(), inventory: matching).first?.slot)
    }

    func testProjectReviewAllowsConfiguredAutomaticSidesWithoutChangingRouting() {
        var selection = current(); selection.filaments = ["PLA"]; selection.filamentMap = [1]; selection.filamentVolumeMap = [0]
        selection.filamentMapMode = .automatic
        let inventory = StudioPrinterSyncInventory(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: [slot()])
        let result = StudioProjectSpoolMatcher.project(selection: selection, colours: ["#FF0000"], catalog: catalog(), inventory: inventory)
        XCTAssertEqual(result.first?.slot?.extruder, 2); XCTAssertEqual(result.first?.exactColour, true)
        XCTAssertEqual(selection.filamentMap, [1]); XCTAssertEqual(selection.filamentMapMode, .automatic)
        selection.filamentMapMode = .custom
        XCTAssertNil(StudioProjectSpoolMatcher.project(selection: selection, colours: ["#FF0000"], catalog: catalog(), inventory: inventory).first?.slot)
    }
}

extension StudioPrinterSyncTests {
    private func genericCatalog(model: String) -> ProfileCatalogState {
        var state = ProfileCatalogState()
        state.printers = [StudioPreset(name: model + " 0.4 nozzle", alias: "", compatible: true,
            nozzleCount: 1, system: true, printerModel: model, nozzleDiameters: [0.4],
            nozzleCapabilities: [.init(logicalExtruder: 1, maximumCount: 1, defaultVolumeType: 0,
                flows: [.init(value: 0, label: "Standard", variant: "Direct Drive Standard")])], physicalExtruderMap: [0])]
        return state
    }
    private func genericReport(code: String = "N1", msg: Int = 0) -> Data {
        Data("""
        {"print":{"command":"push_status","msg":\(msg),"printer_type":"\(code)","gcode_state":"IDLE",
        "nozzle_diameter":"0.4","nozzle_type":"hardened_steel","ams":{"ams_exist_bits":"1","tray_exist_bits":"1",
        "ams":[{"id":"0","tray":[{"id":"0","tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FF0000FF"},
        {"id":"1","tray_type":"PLA","tray_color":"FFFFFFFF"}]}]}}}
        """.utf8)
    }
    private func genericConsume(_ data: Data, observer: inout StudioPrinterSyncObservedInventory,
                                reducer: inout StudioPrinterTelemetryReducer, at time: Double) throws {
        _ = try reducer.consume(data)
        try observer.consume(data, report: reducer.latestH2CEvent?.report, receipt: receipt(time), binding: observer.binding)
    }
    func testA1MiniProjectPairAcceptsBothOrdersWithoutRenewingStatusOnVersionTraffic() throws {
        let catalog = genericCatalog(model: "Bambu Lab A1 mini")
        let status = Data(StudioDeviceUIFixture.a1MiniCapturedStatus.utf8)
        let version = Data(StudioDeviceUIFixture.a1MiniProjects.utf8)
        let partial = Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.04.00.00"}]}}"#.utf8)
        for versionFirst in [true, false] {
            var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
            let events = versionFirst ? [version, status] : [status, version]
            try genericConsume(events[0], observer: &observer, reducer: &reducer, at: 0)
            XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(0)))
            try genericConsume(events[1], observer: &observer, reducer: &reducer, at: 1)
            let originalIdentity = observer.identityReceipt
            try genericConsume(partial, observer: &observer, reducer: &reducer, at: 25)
            try genericConsume(version, observer: &observer, reducer: &reducer, at: 26)
            XCTAssertEqual(observer.identityReceipt, originalIdentity)
            XCTAssertEqual(observer.modelCode, "N1")
            XCTAssertTrue(observer.usesVersionIdentity)
            XCTAssertFalse(observer.modelConflict)
            let spools = try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(26))
            XCTAssertEqual(spools.model, "Bambu Lab A1 mini")
            XCTAssertEqual(spools.slots.map(\.id), ["0:0", "0:1", "0:2", "0:3"])
            XCTAssertEqual(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(26)).legacyNozzleDiameter, 0.4)
            XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(32)))
        }
    }
    func testA1MiniProjectPairRequiresOneMatchingBoardAndOTAWithNoContradictions() throws {
        let version = StudioDeviceUIFixture.a1MiniProjects
        let catalog = genericCatalog(model: "Bambu Lab A1 mini")
        let ota = #"{"name":"ota","project_name":"N1"}"#
        let board = #"{"name":"esp32","project_name":"N1","hw_ver":"AP05"}"#
        let invalid = [
            [ota, #"{"name":"esp32","hw_ver":"AP05"}"#],
            [#"{"name":"ota"}"#, board],
            [ota, board.replacingOccurrences(of: "N1", with: "N2S")],
            [ota, board.replacingOccurrences(of: "AP05", with: "AP04")],
            [ota, #"{"name":"esp32","project_name":"N1","hw_ver":"AP05","product_name":"Bambu Lab A1"}"#],
            [#"{"name":"ota","product_name":"Bambu Lab A1","project_name":"N1"}"#, board],
            [#"{"name":"ota","product_name":null,"project_name":"N1"}"#, board],
            [ota, ota, board], [ota, board, board]
        ]
        for modules in invalid {
            var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
            try genericConsume(genericReport(), observer: &observer, reducer: &reducer, at: 0)
            let bad = #"{"info":{"command":"get_version","module":[\#(modules.joined(separator: ","))]}}"#
            try genericConsume(Data(bad.utf8), observer: &observer, reducer: &reducer, at: 1)
            XCTAssertTrue(observer.modelConflict, bad)
            XCTAssertNil(observer.modelCode)
            XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(1)))
        }
        for code in ["N1", "N2S", "O1C2", "UNKNOWN"] {
            var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
            try genericConsume(genericReport(code: code), observer: &observer, reducer: &reducer, at: 0)
            try genericConsume(Data(version.utf8), observer: &observer, reducer: &reducer, at: 1)
            XCTAssertEqual(observer.modelConflict, code != "N1")
            XCTAssertFalse(observer.usesVersionIdentity)
            if code == "N1" {
                XCTAssertEqual(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(1)).slots.count, 1)
            } else {
                XCTAssertNil(observer.modelCode)
                XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(1)))
            }
        }
    }
    func testGenericSingleNozzleSyncUsesExactConnectedModelAndCatalogTopology() throws {
        for (code, model) in [("N1", "Bambu Lab A1 mini"), ("N2S", "Bambu Lab A1"),
                              ("C12", "Bambu Lab P1S"), ("C11", "Bambu Lab P1P"),
                              ("BL-P001", "Bambu Lab X1 Carbon"), ("BL-P002", "Bambu Lab X1"), ("C13", "Bambu Lab X1E")] {
            var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
            try genericConsume(genericReport(code: code), observer: &observer, reducer: &reducer, at: 0)
            let catalog = genericCatalog(model: model)
            let printer = try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(2))
            XCTAssertEqual(printer.model, model); XCTAssertEqual(printer.legacyNozzleDiameter, 0.4)
            XCTAssertEqual(printer.legacyNozzleType, "hardened_steel")
            XCTAssertTrue(printer.nozzles.isEmpty, "Never invent packed IDs, health status or high-flow capability")
            let spools = try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(2))
            XCTAssertEqual(spools.slots.map(\.id), ["0:0"])
            XCTAssertEqual(spools.slots.first?.logicalExtruder, 1, "Single-tool logical mapping comes from [0], not H2C reversal")
            XCTAssertEqual(spools.slots.first?.physicalExtruderID, 0)
        }
    }
    func testGenericOriginalDomainReceiptExpiresDespiteUnrelatedFreshTraffic() throws {
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try genericConsume(genericReport(), observer: &observer, reducer: &reducer, at: 0)
        let delta = Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":12}}"#.utf8)
        try genericConsume(delta, observer: &observer, reducer: &reducer, at: 29)
        let catalog = genericCatalog(model: "Bambu Lab A1 mini")
        XCTAssertEqual(observer.legacyNozzle?.receipt, receipt(0)); XCTAssertEqual(observer.ams?.receipt, receipt(0))
        XCTAssertNoThrow(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(30)))
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(30.01)))
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(31)))
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(-1)))
    }
    func testGenericPartialAMSAndPartialNozzleCannotBorrowOldValues() throws {
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try genericConsume(genericReport(), observer: &observer, reducer: &reducer, at: 0)
        let partial = Data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"0","tray":[{"id":"0"}]}]}}}"#.utf8)
        try genericConsume(partial, observer: &observer, reducer: &reducer, at: 1)
        let catalog = genericCatalog(model: "Bambu Lab A1 mini")
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(2)))
        XCTAssertNoThrow(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(2)))
        let nozzle = Data(#"{"print":{"command":"push_status","msg":1,"nozzle_type":"stainless_steel"}}"#.utf8)
        try genericConsume(nozzle, observer: &observer, reducer: &reducer, at: 2)
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(2)))
    }
    func testGenericFullOmissionAndModelChangeRetirePriorDomains() throws {
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try genericConsume(genericReport(), observer: &observer, reducer: &reducer, at: 0)
        let full = Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#.utf8)
        try genericConsume(full, observer: &observer, reducer: &reducer, at: 1)
        XCTAssertNil(observer.legacyNozzle); XCTAssertNil(observer.ams)
        try genericConsume(genericReport(), observer: &observer, reducer: &reducer, at: 2)
        let change = Data(#"{"print":{"command":"push_status","msg":1,"printer_type":"C12","gcode_state":"IDLE"}}"#.utf8)
        try genericConsume(change, observer: &observer, reducer: &reducer, at: 3)
        XCTAssertNil(observer.legacyNozzle); XCTAssertNil(observer.ams)
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: genericCatalog(model: "Bambu Lab P1S"), now: receipt(3)))
    }
    func testGenericRejectsUnknownModelsInconsistentTopologyAndRetiredBinding() throws {
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try genericConsume(genericReport(code: "FUTURE"), observer: &observer, reducer: &reducer, at: 0)
        let catalog = genericCatalog(model: "Bambu Lab A1 mini")
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(0)))
        XCTAssertNil(StudioDevicePresentation.exactModelName(code: "Bambu Lab A1 mini"))
        XCTAssertNil(StudioDevicePresentation.exactModelName(code: "A1 mini"))
        try genericConsume(genericReport(), observer: &observer, reducer: &reducer, at: 1)
        var inconsistent = catalog
        var second = try XCTUnwrap(catalog.printers.first); second.physicalExtruderMap = [1]; inconsistent.printers.append(second)
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: inconsistent, now: receipt(1)))
        let original = observer.binding
        let changed = StudioH2CObservationBinding(deviceKey: original.deviceKey, transportSessionID: UUID(),
            selectionGeneration: original.selectionGeneration, connectionGeneration: original.connectionGeneration + 1)
        XCTAssertThrowsError(try observer.consume(genericReport(), report: reducer.latestH2CEvent?.report, receipt: receipt(2), binding: changed))
        XCTAssertThrowsError(try observer.consume(genericReport(), report: reducer.latestH2CEvent?.report, receipt: receipt(0), binding: original))
    }
    func testGenericExplicitMalformedOrUnboundAMSInfoAndUnrepresentedPresenceReject() throws {
        for replacement in ["null", "\"not-hex\"", "\"e01\"", "\"2\""] {
            var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
            let text = String(decoding: genericReport(), as: UTF8.self).replacingOccurrences(of: "\"id\":\"0\",\"tray\"", with: "\"id\":\"0\",\"info\":\(replacement),\"tray\"")
            try genericConsume(Data(text.utf8), observer: &observer, reducer: &reducer, at: 0)
            XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: genericCatalog(model: "Bambu Lab A1 mini"), now: receipt(0)))
        }
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        let missing = String(decoding: genericReport(), as: UTF8.self).replacingOccurrences(of: "\"tray_exist_bits\":\"1\"", with: "\"tray_exist_bits\":\"5\"")
        try genericConsume(Data(missing.utf8), observer: &observer, reducer: &reducer, at: 0)
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: genericCatalog(model: "Bambu Lab A1 mini"), now: receipt(0)))
    }
    func testA2LUsesMixedAMSLiteWireAddressesAndRejectsAliasedPresence() throws {
        // Pinned DevFilaSystem::IsExist/GetTrayId give type 5 unit bit 12
        // and tray bits 24...27. Keep the unit ID from the report.
        let tray = #"{"id":"2","tray_type":"PLA","tray_info_idx":"GFA00","tray_color":"FF0000FF"}"#
        let ams = #"{"id":"16","info":"005","tray":[TRAY]}"#.replacingOccurrences(of: "TRAY", with: tray)
        let text = #"{"print":{"command":"push_status","msg":0,"printer_type":"N9","gcode_state":"IDLE","nozzle_diameter":"0.4","ams":{"ams_exist_bits":"1000","tray_exist_bits":"4000000","ams":[UNIT]}}}"#
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        let catalog = genericCatalog(model: "Bambu Lab A2L")
        let report = text.replacingOccurrences(of: "UNIT", with: ams)
        try genericConsume(Data(report.utf8), observer: &observer, reducer: &reducer, at: 0)
        let slots = try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(1)).slots
        XCTAssertEqual(slots.map(\.id), ["16:2"])
        XCTAssertEqual(slots.first?.logicalExtruder, 1)
        XCTAssertEqual(slots.first?.label, "AMS Lite · Slot 3")
        let alias = ams.replacingOccurrences(of: #""id":"16""#, with: #""id":"17""#)
        let ambiguous = text.replacingOccurrences(of: "UNIT", with: ams + "," + alias)
        try genericConsume(Data(ambiguous.utf8), observer: &observer, reducer: &reducer, at: 2)
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(2)))
    }

    func testGenericModernH2DUsesReportedIDsAndTargetPhysicalMapWithoutH2CReversal() throws {
        let data = Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1D","gcode_state":"IDLE","device":{"extruder":{"state":2,"info":[{"id":0},{"id":1}]},"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0},{"id":1,"diameter":0.4,"type":"HS01","stat":0}]}},"ams":{"ams_exist_bits":"3","tray_exist_bits":"11","ams":[{"id":0,"info":"101","tray":[{"id":0,"tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FF0000FF"}]},{"id":1,"info":"1","tray":[{"id":0,"tray_info_idx":"GFA00","tray_type":"PLA","tray_color":"FFFFFFFF"}]}]}}}"#.utf8)
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try genericConsume(data, observer: &observer, reducer: &reducer, at: 0)
        var catalog = genericCatalog(model: "Bambu Lab H2D")
        catalog.printers[0].nozzleCount = 2; catalog.printers[0].nozzleDiameters = [0.4, 0.4]
        catalog.printers[0].physicalExtruderMap = [1, 0]
        catalog.printers[0].nozzleCapabilities.append(.init(logicalExtruder: 2, maximumCount: 1, defaultVolumeType: 0,
            flows: [.init(value: 0, label: "Standard", variant: "Direct Drive Standard")]))
        let hardware = try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(1))
        XCTAssertNil(hardware.legacyNozzleDiameter); XCTAssertEqual(hardware.nozzles.compactMap(\.id), [0, 1])
        let spools = try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(1))
        XCTAssertEqual(spools.slots.map(\.logicalExtruder), [1, 2])
        catalog.printers[0].physicalExtruderMap = [0, 1]
        let reordered = try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(1))
        XCTAssertEqual(reordered.slots.map(\.logicalExtruder), [2, 1], "Routing follows metadata, never hardcoded model reversal")
        let invalid = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"state\":2", with: "\"state\":1").utf8)
        try genericConsume(invalid, observer: &observer, reducer: &reducer, at: 2)
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(2)))
        XCTAssertThrowsError(try observer.syncInventory(kind: .filaments, catalog: catalog, now: receipt(2)))
    }
    func testGenericModernSingleH2SRequiresCompleteOriginalMountedNozzleReport() throws {
        let data = Data(#"{"print":{"command":"push_status","msg":0,"printer_type":"O1S","gcode_state":"IDLE","device":{"extruder":{"state":1,"info":[{"id":0}]},"nozzle":{"info":[{"id":0,"diameter":0.4,"type":"HS01","stat":0}]}}}}"#.utf8)
        var observer = StudioPrinterSyncObservedInventory(binding: binding), reducer = StudioPrinterTelemetryReducer()
        try genericConsume(data, observer: &observer, reducer: &reducer, at: 0)
        let catalog = genericCatalog(model: "Bambu Lab H2S")
        let inventory = try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(1))
        XCTAssertEqual(inventory.nozzles.first?.id, 0); XCTAssertNil(inventory.legacyNozzleDiameter)
        let before = observer.generation, identity = observer.identityReceipt
        let delta = Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":2}}"#.utf8)
        try genericConsume(delta, observer: &observer, reducer: &reducer, at: 29)
        XCTAssertEqual(observer.generation, before); XCTAssertEqual(observer.identityReceipt, identity)
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(31)))
        try observer.invalidate()
        XCTAssertGreaterThan(observer.generation, before); XCTAssertNil(observer.identityReceipt)
        XCTAssertThrowsError(try observer.syncInventory(kind: .printer, catalog: catalog, now: receipt(1)))
    }
}


extension StudioPrinterSyncTests {
    func testNearestOrangeBeatsWrongColourWithSameFilamentIDAndUnusedTray() {
        let orange = matchingSlot(3, colour: "#D85A05", id: "other-id")
        let blue = matchingSlot(0, colour: "#0066EE")
        let filament = matchingFilament(colour: "#FFA65A")
        let matched = StudioProjectSpoolMatcher.match(filament, slots: [blue, orange], used: [orange.id])
        XCTAssertEqual(matched.slot, orange); XCTAssertFalse(matched.exactColour)
        XCTAssertTrue(StudioProjectSpoolMatcher.reviewNotice([matched]).contains("Exact project color not loaded"))
        XCTAssertEqual(filament.color, "#FFA65A")
    }
    func testOrangeProjectShowsReportedDifferentColourAsSuggestion() {
        let black = matchingSlot(0, colour: "#000000")
        let filament = matchingFilament(colour: "#FF8800")
        let match = StudioProjectSpoolMatcher.match(filament, slots: [black])
        XCTAssertEqual(match.slot?.color, "#000000")
        XCTAssertFalse(match.exactColour)
        XCTAssertEqual(match.suggestion, "AMS A1 · other color")
        XCTAssertEqual(filament.color, "#FF8800")
    }
    func testDarkGreySuggestsBlackWithoutCrossingMaterialOrNozzleConstraints() {
        let black = matchingSlot(0, colour: "#000000", id: "other-id")
        let white = matchingSlot(1, colour: "#FFFFFF")
        let wrongMaterial = matchingSlot(2, colour: "#333333", material: "PETG")
        let wrongSide = matchingSlot(3, colour: "#333333", side: 1)
        let filament = matchingFilament(colour: "#333333")
        XCTAssertEqual(StudioProjectSpoolMatcher.match(filament, slots: [white, wrongMaterial, wrongSide, black]).slot, black)
        let mapped = StudioBridgePrintPlan.autoMap([filament], slots: [black, white])
        XCTAssertEqual(mapped.first?.slot, black); XCTAssertEqual(mapped.first?.color, "#333333")
        XCTAssertEqual(StudioBridgePrintPlan.colorDistance("#ff6a13", "FF6A13FF"), 0, accuracy: 0.000001)
        XCTAssertEqual(StudioBridgePrintPlan.colorDistance("#123456", "#ABCDEF"),
                       StudioBridgePrintPlan.colorDistance("#ABCDEF", "#123456"), accuracy: 0.000001)
        XCTAssertFalse(StudioBridgePrintPlan.colorDistance("bad", "#ABCDEF").isFinite)
    }
}

extension StudioPrinterSyncTests {
    private func routeSlot(_ tray: Int, colour: String, material: String = "PLA", side: Int = 2,
                           filamentID: String = "GFA00") -> StudioPrinterSyncSlot {
        .init(amsID: 0, trayID: tray, physicalExtruderID: side == 1 ? 1 : 0,
              filamentID: filamentID, presetID: "", material: material, color: colour)
    }
    private func routeInventory(_ slots: [StudioPrinterSyncSlot]) -> StudioPrinterSyncInventory {
        .init(kind: .filaments, binding: binding, model: "Bambu Lab H2C", slots: slots)
    }
    private func routeSelection() -> ProfileSelection {
        var selection = current(); selection.filaments = ["PLA", "PLA"]
        selection.filamentMap = [1, 1]; selection.filamentVolumeMap = [0, 0]
        return selection
    }

    func testPrepareAndPrintShowTheSameSyncedSlotForTheCompletedSlice() throws {
        let synced = routeSlot(3, colour: "#FF0000")
        let inventory = routeInventory([routeSlot(0, colour: "#FF0000"), synced])
        let colours = ["#FF0000", "#FF0000"]
        let routing = try StudioCompletedRouting([
            "mode": StudioFilamentMappingMode.automatic.rawValue,
            "checked_extrusion_moves": 1,
            "completed": [["material": 2, "nozzles": [["logical_extruder": 2, "volume_type": 0, "nozzle_group": 0]]]]
        ])
        let states = try XCTUnwrap(StudioProjectPrinterPresence.states(selection: routeSelection(), colours: colours,
            catalog: catalog(), inventory: inventory, routing: routing, syncedSlots: [1: synced]))
        let used = matchingFilament(1, colour: colours[1], id: "GFA00")
        let mapped = StudioBridgePrintPlan.autoMap([used],
            slots: inventory.slots.map { StudioBridgePrintSlot(syncSlot: $0, catalog: catalog()) },
            syncedSlots: [1: StudioBridgePrintSlot(syncSlot: synced, catalog: catalog())])
        let slot = try XCTUnwrap(mapped.first?.slot)
        XCTAssertEqual(states[1], .here(slot: StudioProjectPrinterPresence.slotName(amsID: slot.amsID, trayID: slot.slotID)))
        XCTAssertEqual(states[1], .here(slot: "AMS A4"))
    }

    func testACompatibleRedInADifferentShadeGetsAReviewInsteadOfMissing() throws {
        let selection = routeSelection()
        let colours = ["#A80000", "#FFFFFF"]
        let inventory = routeInventory([
            routeSlot(0, colour: "#E02723FF"),
            routeSlot(1, colour: "#FFFFFF"),
            routeSlot(2, colour: "#A80000", material: "PETG", filamentID: "GFG00")
        ])
        let states = try XCTUnwrap(StudioProjectPrinterPresence.states(selection: selection, colours: colours,
            catalog: catalog(), inventory: inventory))
        XCTAssertEqual(states, [.alternate(slot: "AMS A1", color: "#E02723"), .here(slot: "AMS A2")])
        XCTAssertEqual(StudioProjectPrinterPresence.summary(states, followable: true), "1 spool color to review.")
        XCTAssertTrue(StudioProjectPrinterPresence.text(states[0]).contains("AMS A1"))
        XCTAssertNil(StudioProjectPrinterPresence.sliceNotice(states, used: [2]))
        XCTAssertEqual(StudioProjectPrinterPresence.sliceNotice(states, used: [1]),
                       "Sliced. Review the available spool color when you print.")
        XCTAssertNil(StudioPrinterSyncAction.followedRoutes(selection: selection, colours: colours,
                                                           catalog: catalog(), inventory: inventory))
    }

    func testExactColourRoutesBeatWrongColourAndReversedAMSOrder() throws {
        let selection = routeSelection(), colours = ["#FF0000", "#00FF00"]
        let red = routeSlot(3, colour: "#FF0000FF", filamentID: "GFA99")
        let green = routeSlot(0, colour: "#00ff00"), wrong = routeSlot(1, colour: "#0000FF", side: 1)
        let proposed = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: colours,
            catalog: catalog(), inventory: routeInventory([wrong, green, red])))
        let reversed = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: colours,
            catalog: catalog(), inventory: routeInventory([red, green, wrong])))
        XCTAssertEqual(proposed, reversed)
        XCTAssertEqual(proposed.filamentMapMode, .custom); XCTAssertEqual(proposed.filamentMap, [2, 2])
        XCTAssertEqual(proposed.filamentVolumeMap, [0, 0]); XCTAssertEqual(proposed.filamentNozzleMap, [1])
        XCTAssertEqual(proposed.filaments, selection.filaments); XCTAssertEqual(proposed.process, selection.process)
        XCTAssertEqual(proposed.printer, selection.printer); XCTAssertEqual(proposed.bedType, selection.bedType)
        XCTAssertEqual(selection.filamentMapMode, .automatic); XCTAssertEqual(selection.filamentMap, [1, 1])
    }

    func testExactColourOnConflictingSidesLeavesAutomaticRoutesUnchanged() {
        let selection = routeSelection()
        let slots = [routeSlot(0, colour: "#FF0000", side: 1), routeSlot(1, colour: "#FF0000"),
                     routeSlot(2, colour: "#00FF00")]
        XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"],
            catalog: catalog(), inventory: routeInventory(slots)))
        XCTAssertEqual(selection.filamentMap, [1, 1])
    }

    func testMissingWrongTypeOrInvalidColourCannotPartiallyCommitRoutes() {
        var selection = routeSelection()
        let red = routeSlot(0, colour: "#FF0000")
        selection.filaments[1] = "PETG"
        XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"],
            catalog: catalog(), inventory: routeInventory([red])))
        selection = routeSelection()
        for slots in [[], [routeSlot(1, colour: "#00FF00", material: "PETG", filamentID: "GFG00")],
                      [routeSlot(0, colour: "invalid")]] {
            XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"],
                catalog: catalog(), inventory: routeInventory(slots)))
        }
        XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["invalid", "#00FF00"],
            catalog: catalog(), inventory: routeInventory([red])))
        XCTAssertEqual(selection.filaments.count, 2); XCTAssertEqual(selection.filamentMap, [1, 1])
    }

    func testClosestCompatibleColoursCanBindRoutesWithoutReplacingProjectColours() throws {
        let selection = routeSelection(), colours = ["#FFB347", "#303030"]
        let slots = [routeSlot(0, colour: "#2050FF", side: 1), routeSlot(3, colour: "#CC7000", side: 2),
                     routeSlot(1, colour: "#000000", side: 1), routeSlot(2, colour: "#FFFFFF", side: 2)]
        let inventory = routeInventory(slots)
        let proposed = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: colours,
            catalog: catalog(), inventory: inventory))
        let reversed = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: colours,
            catalog: catalog(), inventory: routeInventory(Array(slots.reversed()))))
        XCTAssertEqual(proposed, reversed); XCTAssertEqual(proposed.filamentMap, [2, 1])
        XCTAssertEqual(proposed.filaments, selection.filaments); XCTAssertEqual(proposed.filamentMapMode, .custom)
        let matches = StudioProjectSpoolMatcher.project(selection: proposed, colours: colours, catalog: catalog(), inventory: inventory)
        XCTAssertEqual(matches.compactMap { $0.slot?.color }, ["#CC7000", "#000000"])
        XCTAssertTrue(matches.allSatisfy { !$0.exactColour })
        XCTAssertFalse(StudioProjectSpoolMatcher.reviewNotice(matches).isEmpty)
        XCTAssertEqual(colours, ["#FFB347", "#303030"])
    }

    /// Owner, 13 Nov 2026: white on the left, red on the right; Filament-Saving
    /// sliced white for the right nozzle and Sync changed nothing.
    func testSyncRoutesFollowWhereEachSpoolIs() throws {
        let selection = routeSelection(), colours = ["#FFFFFF", "#F95D73"]
        let inventory = routeInventory([routeSlot(0, colour: "#FFFFFFFF", side: 1), routeSlot(1, colour: "#000000"),
                                        routeSlot(2, colour: "#F95D73FF"), routeSlot(3, colour: "#000000")])
        let bound = try XCTUnwrap(StudioPrinterSyncAction.followedRoutes(selection: selection, colours: colours,
            catalog: catalog(), inventory: inventory))
        XCTAssertEqual(bound.filamentMapMode, .custom); XCTAssertEqual(bound.filamentMap, [1, 2])
        XCTAssertEqual(bound.filaments, selection.filaments)
        // Every filament is then in the printer on its own nozzle.
        let states = try XCTUnwrap(StudioProjectPrinterPresence.states(selection: bound, colours: colours, catalog: catalog(),
                                                                       inventory: inventory))
        XCTAssertTrue(states.allSatisfy(\.isHere), "\(states)")
        // A second Sync changes nothing; after the spools swap sides it follows again.
        XCTAssertNil(StudioPrinterSyncAction.followedRoutes(selection: bound, colours: colours, catalog: catalog(), inventory: inventory))
        let swapped = routeInventory([routeSlot(0, colour: "#FFFFFF"), routeSlot(2, colour: "#F95D73", side: 1)])
        XCTAssertEqual(StudioPrinterSyncAction.followedRoutes(selection: bound, colours: colours, catalog: catalog(),
                                                              inventory: swapped)?.filamentMap, [2, 1])
    }

    func testSyncRoutesStayWithoutEveryColorLoadedOrInAGroupingThatIsNotTheirs() {
        let selection = routeSelection(), colours = ["#FFFFFF", "#FFB347"]
        // Orange is not in the printer: a nearest-color guess does not move the grouping.
        let guess = routeInventory([routeSlot(0, colour: "#FFFFFF", side: 1), routeSlot(1, colour: "#000000")])
        XCTAssertNil(StudioPrinterSyncAction.followedRoutes(selection: selection, colours: colours, catalog: catalog(), inventory: guess))
        let loaded = routeInventory([routeSlot(0, colour: "#FFFFFF", side: 1), routeSlot(1, colour: "#FFB347")])
        XCTAssertEqual(StudioPrinterSyncAction.followedRoutes(selection: selection, colours: colours, catalog: catalog(),
                                                              inventory: loaded)?.filamentMap, [1, 2])
        for mode in [StudioFilamentMappingMode.convenience, .quality, .customNozzles] {
            var chosen = selection; chosen.filamentMapMode = mode
            XCTAssertNil(StudioPrinterSyncAction.followedRoutes(selection: chosen, colours: colours, catalog: catalog(), inventory: loaded),
                         mode.rawValue)
        }
    }

    func testEquallyClosestColoursOnDifferentSidesAreAmbiguous() {
        let selection = routeSelection()
        let slots = [routeSlot(0, colour: "#CC7000", side: 1), routeSlot(1, colour: "#CC7000", side: 2)]
        XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FFB347", "#FFB347"],
            catalog: catalog(), inventory: routeInventory(slots)))
        XCTAssertEqual(selection.filamentMapMode, .automatic)
    }

    func testSameSideDuplicateExactSpoolsAreUnambiguous() throws {
        let selection = routeSelection()
        let slots = [routeSlot(3, colour: "#FF0000"), routeSlot(0, colour: "#FF0000"), routeSlot(2, colour: "#00FF00")]
        let a = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"],
            catalog: catalog(), inventory: routeInventory(slots)))
        let b = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"],
            catalog: catalog(), inventory: routeInventory(Array(slots.reversed()))))
        XCTAssertEqual(a, b); XCTAssertEqual(a.filamentMap, [2, 2])
    }

    func testExistingCustomGroupsAndOtherAutomaticStrategiesAreNotReplaced() {
        let slots = routeInventory([routeSlot(0, colour: "#FF0000"), routeSlot(1, colour: "#00FF00")])
        let modes: [StudioFilamentMappingMode] = [.custom, .customNozzles, .convenience, .quality]
        for mode in modes {
            var selection = routeSelection(); selection.filamentMapMode = mode; selection.filamentNozzleMap = [7, 9]
            XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"],
                catalog: catalog(), inventory: slots))
            XCTAssertEqual(selection.filamentNozzleMap, [7, 9]); XCTAssertEqual(selection.filamentMapMode, mode)
        }
    }

    func testRouteFlowRetainsValidFlowOtherwiseRequiresOneInstalledVariant() throws {
        var selection = routeSelection(); selection.filamentVolumeMap = [1, 1]
        selection.nozzleVolumeTypes = [0, 2]
        selection.nozzleConfiguration[1] = [.init(volumeType: 0, count: 1), .init(volumeType: 1, count: 1)]
        let slots = routeInventory([routeSlot(0, colour: "#FF0000"), routeSlot(1, colour: "#00FF00")])
        let retained = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"], catalog: catalog(), inventory: slots))
        XCTAssertEqual(retained.filamentVolumeMap, [1, 1])
        selection.filamentVolumeMap = [5, 5]
        XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"], catalog: catalog(), inventory: slots))
        selection.nozzleVolumeTypes = [0, 0]; selection.nozzleConfiguration[1] = [.init(volumeType: 0, count: 1), .init(volumeType: 1, count: 0)]
        let sole = try XCTUnwrap(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"], catalog: catalog(), inventory: slots))
        XCTAssertEqual(sole.filamentVolumeMap, [0, 0])
        selection.nozzleConfiguration[1] = [.init(volumeType: 0, count: 0)]
        XCTAssertNil(StudioProjectSpoolMatcher.matchingRoutes(selection: selection, colours: ["#FF0000", "#00FF00"], catalog: catalog(), inventory: slots))
    }
}

extension StudioPrinterSyncTests {
    /// The device store hands the reducer's parsed envelope to the sync
    /// observer (consume(root:)) instead of parsing the bytes again. It must
    /// observe exactly the same domains, receipts and refusals.
    func testGenericConsumeFromParsedTreeMatchesConsumeFromBytes() throws {
        let messages: [Data] = [
            genericReport(),
            Data(#"{"print":{"command":"push_status","msg":1,"mc_percent":12}}"#.utf8),
            Data(#"{"info":{"command":"get_version","module":[{"name":"ota","sw_ver":"01.02.00.00"}]}}"#.utf8),
            Data(#"{"print":{"command":"push_status","msg":1,"ams":{"ams":[{"id":"0","tray":[{"id":"0"}]}]}}}"#.utf8),
            Data(#"{"print":{"command":"push_status","msg":1,"nozzle_type":"stainless_steel"}}"#.utf8),
            genericReport(),
            Data(#"{"print":{"command":"push_status","msg":1,"printer_type":"C12","gcode_state":"IDLE"}}"#.utf8),
            Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"IDLE"}}"#.utf8),
            genericReport(code: "C12")
        ]
        let start = binding
        var byData = StudioPrinterSyncObservedInventory(binding: start), byTree = StudioPrinterSyncObservedInventory(binding: start)
        var reducer = StudioPrinterTelemetryReducer()
        for (index, data) in messages.enumerated() {
            _ = try reducer.consume(data)
            let report = reducer.latestH2CEvent?.report
            let tree = try StudioPrinterTelemetryReducer.parse(data).tree
            let a = Result { try byData.consume(data, report: report, receipt: receipt(Double(index)), binding: start) }
            let b = Result { try byTree.consume(root: tree, report: report, receipt: receipt(Double(index)), binding: start) }
            XCTAssertEqual((try? a.get()) != nil, (try? b.get()) != nil, "message \(index)")
            XCTAssertEqual(byData, byTree, "message \(index)")
        }
        XCTAssertEqual(byTree.modelCode, "C12")
        let catalog = genericCatalog(model: "Bambu Lab P1S")
        XCTAssertEqual(try byData.syncInventory(kind: .filaments, catalog: catalog, now: receipt(8)),
                       try byTree.syncInventory(kind: .filaments, catalog: catalog, now: receipt(8)))
        // Refusals: an older receipt, a replaced binding, and a status patch
        // whose envelope is not a push_status report.
        let patch = reducer.latestH2CEvent?.report
        XCTAssertThrowsError(try byTree.consume(root: [:], report: patch, receipt: receipt(1), binding: start))
        let changed = StudioH2CObservationBinding(deviceKey: start.deviceKey, transportSessionID: UUID(),
            selectionGeneration: start.selectionGeneration, connectionGeneration: start.connectionGeneration + 1)
        XCTAssertThrowsError(try byTree.consume(root: [:], report: patch, receipt: receipt(9), binding: changed))
        XCTAssertThrowsError(try byTree.consume(root: ["print": .object(["command": .string("set_bed_temp")])],
                                                report: patch, receipt: receipt(9), binding: start)) {
            XCTAssertEqual($0.localizedDescription, StudioPrinterSyncError.incomplete("status report").localizedDescription)
        }
        XCTAssertThrowsError(try byData.consume(Data(#"{"print":{"command":"set_bed_temp"}}"#.utf8),
                                                report: patch, receipt: receipt(9), binding: start)) {
            XCTAssertEqual($0.localizedDescription, StudioPrinterSyncError.incomplete("status report").localizedDescription)
        }
    }
}

extension StudioPrinterSyncTests {
    private func autoNozzle(_ id: Int, _ diameter: Double = 0.4, type: String = "HS01") -> StudioPrinterNozzle {
        .init(id: id, position: nil, location: nil, diameter: diameter, type: type, status: 0,
              filamentID: nil, color: nil, wear: nil)
    }

    @MainActor func testAutomaticPlanningAcrossAllBundledModelsWithAndWithoutAMS() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        XCTAssertNil(model.error)
        XCTAssertEqual(Set(StudioPrinterAcceptanceCases.catalog.map(\.model)),
                       Set(model.catalog.printers.filter { $0.origin == .system }.map(\.printerModel)))
        for (name, code) in StudioPrinterAcceptanceCases.catalog {
            let id = binding
            let printer = try XCTUnwrap(model.catalog.printers.first { $0.name == name + " 0.4 nozzle" }, code)
            let loaded = await model.choices(printer: printer.name, process: printer.defaultProcess)
            let choices = try XCTUnwrap(loaded, code)
            let preset = try XCTUnwrap(choices.filaments.first {
                $0.origin == .system && $0.compatible && $0.name.hasPrefix(code == "N6" ? "Generic PLA @BBL X2D 0.4 nozzle" : "Bambu PLA Basic")
            }, code)
            let physical = try XCTUnwrap(printer.physicalExtruderMap.first, code)
            var feed = StudioPrinterSyncSlot(amsID: 0, trayID: 3, physicalExtruderID: physical,
                filamentID: preset.filamentID, presetID: preset.settingID, material: "PLA", color: "#E24C22FF", logicalExtruderID: 1)
            var hardware = StudioPrinterSyncInventory(kind: .printer, binding: id, model: name)
            if let rack = StudioRackPrinter(code: code) {
                feed.amsID = 32
                feed.legacyTrayID = rack.trayBase + feed.trayID
                hardware.rackFeeds = [.init(spool: feed, nozzleDiameter: 0.4, nozzleFlow: 0)]
            } else if printer.nozzleCount == 2 {
                hardware.nozzles = printer.physicalExtruderMap.map { autoNozzle($0) }
            } else {
                hardware.legacyNozzleDiameter = 0.4
            }
            let resolved = try StudioPrinterSyncAction.automaticTargets(hardware: hardware, current: model.selection, catalog: model.catalog)
            XCTAssertEqual(resolved.first?.name, printer.name, code)
            let spools = StudioPrinterSyncInventory(kind: .filaments, binding: id, model: name, slots: [feed])
            let draft = try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: spools),
                printer: printer, current: model.selection, colors: ["#222222"], previous: model.catalog,
                choices: choices, untouched: true, origin: nil)
            XCTAssertEqual(draft.selection.printer, printer.name, code)
            XCTAssertEqual(draft.colors, ["#E24C22"], code)
            XCTAssertEqual(draft.slots[0], feed, code)
            XCTAssertEqual(draft.selection.filamentMap, [1], code)
            XCTAssertEqual(draft.changedColors, [0], code)
            XCTAssertNil(StudioProfileChoice.nozzleIssue(draft.selection, printer: printer), code)
            // No verified AMS/external color means no color edit.
            let noSpools = try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: nil),
                printer: printer, current: draft.selection, colors: draft.colors, previous: choices,
                choices: choices, untouched: false, origin: nil)
            XCTAssertEqual(noSpools.colors, draft.colors, code)
            XCTAssertTrue(noSpools.changedColors.isEmpty, code)
            XCTAssertTrue(noSpools.slots.isEmpty, code)
        }
    }

    func testAutomaticNozzlePreferenceAndFixedDualDisagreement() throws {
        var choices = catalog()
        let printer = choices.printers[0]
        for size in [0.6, 0.2] {
            var preset = printer
            preset = .init(name: "H2C \(size)", alias: "", compatible: true, nozzleCount: 2,
                           system: true, printerModel: printer.printerModel, nozzleDiameters: [size, size],
                           nozzleCapabilities: printer.nozzleCapabilities, physicalExtruderMap: [1, 0])
            choices.printers.append(preset)
        }
        var setup = current()
        var hardware = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: printer.printerModel,
                                                  nozzles: [autoNozzle(0, 0.6), autoNozzle(1, 0.2)])
        func first() throws -> String? {
            try StudioPrinterSyncAction.automaticTargets(hardware: hardware, current: setup, catalog: choices).first?.name
        }
        XCTAssertEqual(try first(), "H2C 0.2")
        hardware.nozzles.append(autoNozzle(17))
        XCTAssertEqual(try first(), printer.name)
        setup.printer = "H2C 0.6"
        XCTAssertEqual(try first(), setup.printer)
        setup.severalSizes = true
        XCTAssertThrowsError(try first())
        setup.severalSizes = false
        hardware = .init(kind: .printer, binding: binding, model: "Bambu Lab X2D", nozzles: hardware.nozzles)
        choices.printers[0].printerModel = hardware.model
        choices.printers[0].physicalExtruderMap = [1, 0]
        XCTAssertThrowsError(try first())
    }

    func testSyncNowRematchesOnlyUntouchedSystemMaterialRows() throws {
        let choices = catalog(), printer = choices.printers[0], id = binding
        let hardware = StudioPrinterSyncInventory(kind: .printer, binding: id, model: printer.printerModel,
                                                  nozzles: [autoNozzle(0), autoNozzle(1)])
        let spools = StudioPrinterSyncInventory(kind: .filaments, binding: id, model: hardware.model, slots: [slot()])
        var previous = choices
        previous.filaments[0] = StudioPreset(name: "PLA @A1", alias: "PLA", compatible: true, system: true,
                                             filamentType: "PLA", filamentID: "GFA00")
        var active = current()
        active.filaments = ["PLA @A1", "PETG"]
        let colors = ["#FF0000", "#123456"]
        let origin = StudioPrinterSyncAction.AutomaticOrigin(project: UUID(), deviceKey: id.deviceKey,
            filaments: ["PLA", "PETG"], colors: colors, slots: [0: slot()], protected: [])
        active.printer = "Bambu Lab A1 0.4 nozzle"
        previous.printers = [StudioPreset(name: active.printer, alias: "", compatible: true, system: true,
                                          printerModel: "Bambu Lab A1")]
        func draft(_ colors: [String], restoring: Bool = true, withAMS: Bool = true) throws -> StudioPrinterSyncAction.AutomaticDraft {
            try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: withAMS ? spools : nil),
                printer: printer, current: active, colors: colors, previous: previous, choices: choices,
                untouched: false, origin: origin, restoring: restoring)
        }
        XCTAssertNil(try draft(colors, restoring: false).slots[0])
        let restored = try draft(colors)
        XCTAssertEqual(restored.slots[0], slot())
        XCTAssertEqual(restored.selection.filaments, ["PLA", "PETG"])
        XCTAssertEqual(restored.colors, colors)
        XCTAssertTrue(restored.protected.isEmpty)
        let manual = try draft(["#ABCDEF", "#123456"])
        XCTAssertEqual(manual.colors, ["#ABCDEF", "#123456"])
        XCTAssertTrue(manual.protected.contains(0))
        XCTAssertNil(manual.slots[0])
        let missing = try draft(colors, withAMS: false)
        XCTAssertEqual(missing.colors, colors)
        XCTAssertTrue(missing.slots.isEmpty)
        previous.filaments[0].origin = .user
        XCTAssertThrowsError(try draft(colors, restoring: false))
        XCTAssertThrowsError(try draft(colors)) { error in
            XCTAssertTrue(error.localizedDescription.contains("saved filament"))
        }
    }

    func testAutomaticPaletteKeepsIndicesAndConvergesAcrossRefillsAndManualEdits() throws {
        let choices = catalog(), id = binding, printer = choices.printers[0]
        let hardware = StudioPrinterSyncInventory(kind: .printer, binding: id, model: printer.printerModel,
                                                 nozzles: [autoNozzle(0), autoNozzle(1)])
        var red = slot(3), green = slot(0)
        red.color = "#DD0000FF"
        green.color = "#00DD00FF"
        func apply(_ selection: ProfileSelection, _ colors: [String], _ slots: [StudioPrinterSyncSlot],
                   origin: StudioPrinterSyncAction.AutomaticOrigin? = nil) throws -> StudioPrinterSyncAction.AutomaticDraft {
            let spools = StudioPrinterSyncInventory(kind: .filaments, binding: id, model: hardware.model, slots: slots)
            return try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: spools), printer: printer,
                current: selection, colors: colors, previous: choices, choices: choices, untouched: false, origin: origin)
        }
        func origin(_ draft: StudioPrinterSyncAction.AutomaticDraft) -> StudioPrinterSyncAction.AutomaticOrigin {
            .init(project: UUID(), deviceKey: id.deviceKey, filaments: draft.selection.filaments, colors: draft.colors,
                  slots: draft.slots, protected: draft.protected)
        }
        var source = current()
        source.filaments = ["PLA", "PLA"]
        let first = try apply(source, ["#DD0000", "#00DD00"], [green, red])
        XCTAssertEqual(first.slots[0], red)
        XCTAssertEqual(first.slots[1], green)
        XCTAssertTrue(first.changedColors.isEmpty)
        red.color = "#001122FF"
        let second = try apply(first.selection, first.colors, [green, red], origin: origin(first))
        XCTAssertEqual(second.colors, ["#001122", "#00DD00"])
        XCTAssertEqual(second.changedColors, [0])
        let third = try apply(second.selection, second.colors, [red, green], origin: origin(second))
        XCTAssertEqual(third.selection, second.selection)
        XCTAssertTrue(third.changedColors.isEmpty)
        let manual = try apply(third.selection, ["#ABCDEF", "#00DD00"], [red, green], origin: origin(third))
        XCTAssertEqual(manual.colors, ["#ABCDEF", "#00DD00"])
        XCTAssertNil(manual.slots[0])
        XCTAssertEqual(manual.selection.filaments.count, 2)
        var unknown = slot(2, filament: "unknown")
        unknown.material = "Unknown"
        let fourth = try apply(manual.selection, manual.colors, [unknown, green], origin: origin(manual))
        XCTAssertEqual(fourth.colors, manual.colors)
        XCTAssertEqual(fourth.unmatched, 1)
    }

    func testAutomaticUniqueCompatibleColorsPreserveManualSidesAndUnrelatedRows() throws {
        let choices = catalog(), id = binding, printer = choices.printers[0]
        let hardware = StudioPrinterSyncInventory(kind: .printer, binding: id, model: printer.printerModel,
                                                 nozzles: [autoNozzle(0), autoNozzle(1)])
        var source = current()
        source.filamentMapMode = .custom
        var red = slot(2)
        red.physicalExtruderID = 1
        let spools = StudioPrinterSyncInventory(kind: .filaments, binding: id, model: hardware.model, slots: [red])
        let draft = try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: spools), printer: printer,
            current: source, colors: ["#000000", "#112233"], previous: choices, choices: choices, untouched: false, origin: nil)
        XCTAssertEqual(draft.colors, ["#FF0000", "#112233"])
        XCTAssertEqual(draft.selection.filaments, source.filaments)
        XCTAssertEqual(draft.selection.filamentMap, source.filamentMap)
        XCTAssertEqual(draft.selection.filamentMapMode, .custom)
    }
}

extension StudioPrinterSyncTests {
    private func mappedPalette(_ current: ProfileSelection, colors: [String], spools: [StudioPrinterSyncSlot],
                               choices: ProfileCatalogState, untouched: Bool = false,
                               explicit: [Int: StudioPrinterSyncSlot] = [:], usedRows: Set<Int>? = nil,
                               remaining: [String: Int] = [:]) throws -> StudioPrinterSyncAction.AutomaticDraft {
        let id = binding, printer = choices.printers[0]
        let hardware = StudioPrinterSyncInventory(kind: .printer, binding: id, model: printer.printerModel,
                                                 nozzles: [autoNozzle(0), autoNozzle(1)])
        let inventory = StudioPrinterSyncInventory(kind: .filaments, binding: id, model: hardware.model, slots: spools)
        return try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: inventory), printer: printer,
            current: current, colors: colors, previous: choices, choices: choices, untouched: untouched, origin: nil,
            explicit: explicit, usedRows: usedRows, remainingBySlotID: remaining)
    }

    func testAutomaticDirectOverwriteRebuildsOnlyUntouchedRowsInTrayOrder() throws {
        let choices = catalog()
        var green = slot(1), blue = slot(3)
        green.color = "#00FF00FF"
        blue.color = "#0000FFFF"
        let first = try mappedPalette(current(), colors: ["#222222", "#555555"],
            spools: [blue, slot(2), green, slot(0)], choices: choices, untouched: true)
        XCTAssertEqual(first.colors, ["#FF0000", "#00FF00", "#FF0000", "#0000FF"])
        XCTAssertEqual(first.selection.filamentMap, [2, 2, 2, 2])
        XCTAssertEqual(first.selection.filamentVolumeMap, [0, 0, 0, 0])
        let shorter = try mappedPalette(first.selection, colors: first.colors, spools: [blue], choices: choices, untouched: true)
        XCTAssertEqual(shorter.colors, ["#0000FF"])
        XCTAssertEqual(shorter.selection.filaments, ["PLA"])
        XCTAssertEqual(shorter.selection.filamentMap, [2])
        XCTAssertEqual(shorter.selection.filamentVolumeMap, [0])
        XCTAssertEqual(shorter.slots, [0: blue])
        let empty = try mappedPalette(first.selection, colors: first.colors, spools: [], choices: choices, untouched: true)
        XCTAssertEqual(empty.selection, first.selection)
        XCTAssertEqual(empty.colors, first.colors)
    }

    func testAutomaticMappingReservesMaterialIdentityBeforeColorAndTrayOrder() throws {
        var choices = catalog()
        choices.filaments.append(StudioPreset(name: "PLA Matte", alias: "PLA Matte", compatible: true, system: true,
            filamentType: "PLA", filamentID: "GFA01", settingID: "preset-matte", filamentExtruderVariants: ["Direct Drive Standard"]))
        var source = current()
        source.filaments = ["PLA", "PLA Matte"]
        let basic = slot(3), matte = slot(0, filament: "GFA01")
        let sameRGB = try mappedPalette(source, colors: ["#FF0000", "#FF0000"], spools: [matte, basic], choices: choices)
        XCTAssertEqual(sameRGB.slots, [0: basic, 1: matte])
        XCTAssertEqual(sameRGB.selection.filaments, source.filaments)
        var changed = matte
        changed.color = "#010203FF"
        let reversed = try mappedPalette(source, colors: ["#010203", "#FF0000"], spools: [changed, basic], choices: choices)
        XCTAssertEqual(reversed.colors, ["#FF0000", "#010203"])
        XCTAssertEqual(reversed.selection.filaments, source.filaments)
    }

    func testAutomaticMappingRanksAllRowsAndAppendsOnlyUnrepresentedPairs() throws {
        let choices = catalog()
        var source = current()
        source.filaments = ["PLA", "PLA"]
        var near = slot(1), spare = slot(2), duplicate = slot(3)
        near.color = "#C30000FF"
        spare.color = "#0011FFFF"
        duplicate.color = spare.color
        // Row 0 is closer to bright red than row 1's alternatives. The even
        // closer row 1 must win red regardless of source order.
        let result = try mappedPalette(source, colors: ["#ED0000", "#FE0000"], spools: [duplicate, near, slot(0), spare], choices: choices)
        XCTAssertEqual(result.slots, [0: near, 1: slot(0), 2: spare])
        XCTAssertEqual(result.colors, ["#C30000", "#FF0000", "#0011FF"])
        XCTAssertEqual(result.unmatched, 0)
        let again = try mappedPalette(result.selection, colors: result.colors, spools: [near, slot(0), spare, duplicate], choices: choices)
        XCTAssertEqual(again.selection, result.selection)
        XCTAssertTrue(again.changedColors.isEmpty)
    }

    func testAutomaticMappingKeepsUserTuningWithoutBlockingHardwareOrOtherSpools() throws {
        var choices = catalog()
        choices.filaments.append(StudioPreset(name: "My PLA", alias: "PLA", compatible: true, system: false,
            filamentType: "PLA", filamentID: "GFA01", settingID: "my-pla", inherits: "PLA Matte",
            filamentExtruderVariants: ["Direct Drive Standard"], origin: .user))
        var source = current()
        source.filaments[0] = "My PLA"
        let colors = ["#FF8800", "#224466"]
        let draft = try mappedPalette(source, colors: colors, spools: [slot(0)], choices: choices)
        XCTAssertEqual(draft.selection.filaments, ["My PLA", "PETG", "PLA"])
        XCTAssertEqual(draft.colors, colors + ["#FF0000"])
        XCTAssertEqual(draft.selection.nozzleConfiguration[1].first?.count, 1)
        XCTAssertEqual(draft.slots, [2: slot(0)])
        let exact = slot(1, filament: "GFA01", preset: "my-pla")
        let matched = try mappedPalette(source, colors: colors, spools: [exact], choices: choices)
        XCTAssertEqual(matched.selection.filaments, source.filaments)
        XCTAssertEqual(matched.colors, ["#FF0000", "#224466"])
        XCTAssertEqual(matched.slots, [0: exact])
    }

    func testAutomaticMappingKeepsPaintRowsDistinctWhenSharingAndRestocking() throws {
        let choices = catalog()
        var source = current()
        source.filaments = ["PLA", "PLA"]
        let red = slot(2)
        let first = try mappedPalette(source, colors: ["#FF0000", "#EC0000"], spools: [red], choices: choices, explicit: [0: red])
        XCTAssertEqual(first.slots, [0: red, 1: red])
        XCTAssertEqual(first.selection.filaments.count, 2)
        XCTAssertEqual(first.colors, ["#FF0000", "#FF0000"])
        XCTAssertEqual(first.unmatched, 0)
        let same = try mappedPalette(first.selection, colors: first.colors, spools: [red], choices: choices, explicit: first.slots)
        XCTAssertEqual(same.slots, first.slots)
        XCTAssertTrue(same.changedColors.isEmpty)
        var blue = slot(0)
        blue.color = "#2233FFFF"
        let restocked = try mappedPalette(same.selection, colors: same.colors, spools: [red, blue],
                                          choices: choices, explicit: same.slots)
        XCTAssertEqual(restocked.slots, [0: red, 1: blue])
        XCTAssertEqual(restocked.colors, ["#FF0000", "#2233FF"])
        XCTAssertEqual(restocked.selection.filaments.count, 2)
    }
}

extension StudioPrinterSyncTests {
    func testAutomaticMappingUnusedRedCannotTakeThePrintedRowsClosestTray() throws {
        var source = current()
        source.filaments = ["PLA", "PLA"]
        var blue = slot(1)
        blue.color = "#0000FFFF"
        let red = slot(0)
        let mapped = try mappedPalette(source, colors: ["#FF0000", "#FA0000"], spools: [blue, red],
                                       choices: catalog(), explicit: [0: red], usedRows: [1])
        XCTAssertNil(mapped.slots[0])
        XCTAssertEqual(mapped.slots[1], red)
        XCTAssertEqual(mapped.slots[2], blue)
        XCTAssertEqual(mapped.colors, ["#FF0000", "#FF0000", "#0000FF"])
    }

    func testAutomaticUsageIncludesPaintedPartsSupportModifiersAndLayerChangesAcrossPlates() throws {
        var object = StudioObject(id: "first", name: "", instances: [], dimensions: [])
        object.ownSettings["raft_layers"] = "2"
        object.volumes = [try XCTUnwrap(StudioVolume(json: ["id": "modifier", "type": StudioVolumeKind.modifier.rawValue, "extruder": 6]))]
        let settings = ["enable_support": "0", "raft_layers": "0", "support_filament": "4", "support_interface_filament": "5"]
        let tool = StudioLayerMarker(z: 2.0, kind: .filamentChange, filament: 7)
        let used = StudioPrinterSyncAction.usedProjectRows(parts: [2, 3], count: 7, objects: [object], settings: settings, markers: [2: [tool]])
        XCTAssertEqual(used, Set(1...6))
        XCTAssertNil(StudioPrinterSyncAction.usedProjectRows(parts: nil, count: 7, objects: [object], settings: settings, markers: [:]))
    }

    func testAutomaticMappingRanksColorBeforeSameClassSettingAndUsesRemainingForTies() throws {
        let choices = catalog()
        var white = slot(0, preset: "preset-pla")
        white.color = "#FFFFFFFF"
        let red = slot(1, preset: "another-pla")
        let mapped = try mappedPalette(current(), colors: ["#FF0000", "#BBBBAA"], spools: [white, red], choices: choices)
        XCTAssertEqual(mapped.slots[0], red)
        var twin = red
        twin.trayID = 3
        let tie = try mappedPalette(current(), colors: ["#FF0000", "#BBBBAA"], spools: [red, twin],
                                    choices: choices, remaining: [red.id: 75, twin.id: 12])
        XCTAssertEqual(tie.slots[0], twin)
    }

    @MainActor func testAutomaticPrinterSwitchProtectsSavedFiveWallProcess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(autosavePolicy: .immediate, storageRoot: root)
        await model.start()
        _ = await model.updateSettings(["wall_loops": "5"])
        let saved = await model.savePreset(.init(scope: .process), name: "Five walls", replace: false)
        XCTAssertTrue(saved, model.error ?? "")
        XCTAssertTrue(model.presetDifference.process.isEmpty)
        let printer = try XCTUnwrap(model.catalog.printers.first { $0.name == "Bambu Lab A1 mini 0.4 nozzle" })
        let loaded = await model.choices(printer: printer.name, process: printer.defaultProcess)
        let choices = try XCTUnwrap(loaded)
        let hardware = StudioPrinterSyncInventory(kind: .printer, binding: binding, model: printer.printerModel,
                                                  legacyNozzleDiameter: 0.4)
        XCTAssertThrowsError(try StudioPrinterSync.automaticDraft(inputs: .init(hardware: hardware, spools: nil),
            printer: printer, current: model.selection, colors: ["#000000"], previous: model.catalog,
            choices: choices, untouched: false, origin: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("saved process"), error.localizedDescription)
        }
        XCTAssertEqual(model.effectiveSettings["wall_loops"], "5")
        XCTAssertEqual(model.selection.process, "Five walls")
    }
}
