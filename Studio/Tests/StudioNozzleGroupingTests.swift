import Foundation
import XCTest
@testable import Studio

/// Milestone 1b: the H2C nozzle grouping rules (no core, no printer).
final class StudioNozzleGroupingTests: XCTestCase {
    private typealias G = StudioNozzleGrouping

    /// An H2C-like setup: left Standard ×1, right Standard ×2 + High Flow ×4;
    /// PLA left, PETG and TPU right.
    private func context(mode: StudioFilamentMappingMode = .custom, map: [Int] = [1, 2, 2], flows: [Int] = [0, 0, 0],
                         settings extra: [String: String] = [:], petgVariants: [String]? = nil) -> G.Context {
        let flowsLeft: [[String: Any]] = [["value": 0, "label": "Standard", "variant": "Direct Drive Standard"]]
        let flowsRight: [[String: Any]] = [["value": 0, "label": "Standard", "variant": "Direct Drive Standard"],
                                           ["value": 1, "label": "High Flow", "variant": "Direct Drive High Flow"]]
        let catalog = ProfileCatalogState([
            "printers": [["name": "Bambu Lab H2C 0.4 nozzle", "printer_model": "Bambu Lab H2C", "nozzle_diameters": [0.4, 0.4],
                          "filament_mapping_modes": ["Auto For Flush", "Auto For Match", "Manual"],
                          "nozzle_capabilities": [
                            ["logical_extruder": 1, "maximum_count": 1, "default_volume_type": 0, "flow_types": flowsLeft],
                            ["logical_extruder": 2, "maximum_count": 6, "default_volume_type": 0, "flow_types": flowsRight]]]],
            "filaments": [
                ["name": "PLA @H2C", "alias": "Generic PLA", "filament_type": "PLA",
                 "filament_extruder_variants": ["Direct Drive Standard", "Direct Drive High Flow"]],
                ["name": "PETG @H2C", "alias": "Generic PETG", "filament_type": "PETG", "filament_id": "GFG99",
                 "filament_extruder_variants": petgVariants ?? ["Direct Drive Standard", "Direct Drive High Flow"],
                 "device": ["filament_is_support": "0"]],
                ["name": "TPU @H2C", "alias": "Generic TPU", "filament_type": "TPU",
                 "filament_extruder_variants": ["Direct Drive Standard", "Direct Drive High Flow"]]]])
        var selection = ProfileSelection()
        selection.printer = "Bambu Lab H2C 0.4 nozzle"
        selection.filaments = ["PLA @H2C", "PETG @H2C", "TPU @H2C"]
        selection.filamentMap = map
        selection.filamentVolumeMap = flows
        selection.filamentMapMode = mode
        selection.nozzleVolumeTypes = [0, 2]
        selection.nozzleConfiguration = [[StudioNozzleCount(volumeType: 0, count: 1)],
                                         [StudioNozzleCount(volumeType: 0, count: 2), StudioNozzleCount(volumeType: 1, count: 4)]]
        var settings = ["filament_type": "PLA;PETG;TPU", "filament_colour": "#FFFFFF;#202020;#FF0000",
                        "filament_printable": "3,3,2", "nozzle_diameter": "0.4,0.4", "nozzle_type": "hardened_steel,hardened_steel",
                        "required_nozzle_HRC": "0,0,0"]
        settings.merge(extra) { $1 }
        return G.Context(selection: selection, settings: settings, catalog: catalog,
                         rules: G.Rules(hardness: G.Rules.fallbackHardness,
                                        incompatible: ["High Flow": ["0.4": ["Generic PETG"]]]))
    }

    func testFilamentsFollowTheMapAndAutomaticModesShowTheSlicedSides() {
        let custom = G.filaments(context())
        XCTAssertEqual(custom.map(\.side), [1, 2, 2])
        XCTAssertEqual(custom.map(\.type), ["PLA", "PETG", "TPU"])
        XCTAssertEqual(custom[1].color, "#202020")
        XCTAssertEqual(G.filaments(context(), actualSides: [2, 1, 2]).map(\.side), [1, 2, 2], "Custom keeps its own sides")
        XCTAssertEqual(G.filaments(context(mode: .automatic), actualSides: [2, 0, 2]).map(\.side), [2, 2, 2],
                       "An automatic mode shows what the slice chose; 0 keeps the seed")
    }

    func testTPUPrintsOnlyOnTheRightNozzle() {
        let issue = G.moveIssue(2, to: G.left, flow: 0, context: context())
        XCTAssertEqual(issue, "TPU prints only on the right nozzle.")
        XCTAssertNil(G.flow(for: 2, on: G.left, context: context()))
        XCTAssertEqual(G.blockedMove(2, to: G.left, context: context()), "TPU prints only on the right nozzle.")
        XCTAssertNil(G.blockedMove(1, to: G.left, context: context()), "PETG may move left")
        XCTAssertEqual(G.flow(for: 1, on: G.left, context: context()), 0)
    }

    func testNozzleHardnessFlowSetupVariantAndSizeLimits() {
        let hard = context(settings: ["required_nozzle_HRC": "0,40,0", "nozzle_type": "stainless_steel,hardened_steel"])
        XCTAssertEqual(G.moveIssue(1, to: G.left, flow: 0, context: hard), "PETG needs a harder nozzle than the left stainless steel nozzle.")
        XCTAssertNil(G.moveIssue(1, to: G.right, flow: 0, context: hard))
        XCTAssertEqual(G.moveIssue(0, to: G.left, flow: 1, context: context()), "The left nozzle has no High Flow hotend set up.")
        let noHighFlow = context(petgVariants: ["Direct Drive Standard"])
        XCTAssertEqual(G.moveIssue(1, to: G.right, flow: 1, context: noHighFlow), "PETG has no High Flow profile for the right nozzle.")
        XCTAssertEqual(G.moveIssue(1, to: G.right, flow: 1, context: context()), "Generic PETG can't print with a 0.4 mm High Flow nozzle.")
        XCTAssertNil(G.moveIssue(0, to: G.right, flow: 1, context: context()), "PLA may use the right High Flow hotends")
    }

    func testMovingSwitchesToCustomFromTheSlicedGrouping() {
        let automatic = context(mode: .automatic, map: [1, 1, 2])
        let proposed = G.moving(0, to: G.right, flow: 0, context: automatic, actualSides: [1, 2, 2])
        XCTAssertEqual(proposed.filamentMapMode, .custom)
        XCTAssertEqual(proposed.filamentMap, [2, 2, 2], "Seeded from the sliced sides, then moved")
        XCTAssertEqual(proposed.filamentVolumeMap, [0, 0, 0])
        let back = G.switching(to: .automatic, context: context())
        XCTAssertEqual(back.filamentMapMode, .automatic)
        XCTAssertEqual(back.filamentMap, [1, 2, 2], "Switching mode keeps the seeds")
        XCTAssertEqual(G.choosingHotend(0, flow: 1, context: context()).filamentVolumeMap, [1, 0, 0])
        XCTAssertTrue(G.switching(to: .convenience, context: context()).hasSameProfileInputs(as: context().selection))
    }

    func testModesMatchDesktopAndConvenienceNeedsThePrinter() {
        let modes = G.modes(context(), convenienceReason: "Connect to the printer in Device to use this.")
        XCTAssertEqual(modes.map(\.mode), [.automatic, .convenience, .custom, .customNozzles], "Quality only with different extruder types")
        XCTAssertEqual(modes[1].reason, "Connect to the printer in Device to use this.")
        XCTAssertNil(modes[0].reason)
        XCTAssertEqual(G.convenienceReason(inventory: nil, projectPrinterModel: "Bambu Lab H2C"), "A current filament report is needed. Check the connection in Device, then tap Sync in Prepare.")
        XCTAssertEqual(G.convenienceReason(inventory: .failure(StudioPrinterSyncError.needsConnection), projectPrinterModel: "Bambu Lab H2C"),
                       "A current filament report is needed. Check the connection in Device, then tap Sync in Prepare.")
        XCTAssertEqual(G.convenienceReason(inventory: nil, projectPrinterModel: "Bambu Lab X1 Carbon"), "Convenience works with an H2C project.")
    }

    func testManualGroupsSeedPerRouteAndKeepImportedIdentities() {
        let seeded = G.switching(to: .customNozzles, context: context())
        XCTAssertEqual(seeded.filamentMapMode, .customNozzles)
        XCTAssertEqual(seeded.filamentNozzleMap, [1, 2, 2], "Same side/flow initially shares a group")
        XCTAssertNil(G.nozzleGroupIssue(seeded, context: context()))
        var imported = context(mode: .customNozzles)
        imported.selection.filamentNozzleMap = [99, 77, 100]
        XCTAssertEqual(G.switching(to: .customNozzles, context: imported), imported.selection)
        let ordinary = G.switching(to: .custom, context: imported)
        XCTAssertEqual(ordinary.filamentMapMode, .custom, "Custom must actually leave Nozzle Manual")
        XCTAssertEqual(ordinary.filamentNozzleMap, [99, 77, 100], "Changing mode does not renumber retained IDs")
    }

    func testSplitAndJoinPreserveUnrelatedGroups() throws {
        var value = context(mode: .customNozzles)
        value.selection.filamentNozzleMap = [99, 77, 77]
        let split = try XCTUnwrap(G.assigningGroup(1, to: nil, context: value))
        XCTAssertEqual(split.filamentNozzleMap[0], 99)
        XCTAssertEqual(split.filamentNozzleMap[2], 77)
        XCTAssertNotEqual(split.filamentNozzleMap[1], 77)
        XCTAssertNil(G.nozzleGroupIssue(split, context: value))
        XCTAssertEqual(split.filamentMap, value.selection.filamentMap)
        XCTAssertEqual(split.filamentVolumeMap, value.selection.filamentVolumeMap)
        var separate = value; separate.selection = split
        let joined = try XCTUnwrap(G.assigningGroup(1, to: 77, context: separate))
        XCTAssertEqual(joined, value.selection)
        XCTAssertNotNil(G.groupAssignmentIssue(0, to: nil, context: value), "Already dedicated is a no-op")
        XCTAssertNil(G.assigningGroup(1, to: 500, context: value), "Stale menu group must not be recreated")
    }

    func testGroupCapacityAndSideEligibilityBlockInvalidProposals() throws {
        var sharedLeft = context(mode: .customNozzles, map: [1, 1, 2])
        sharedLeft.selection.filamentNozzleMap = [4, 4, 7]
        let split = try XCTUnwrap(G.assigningGroup(0, to: nil, context: sharedLeft))
        XCTAssertTrue(G.nozzleGroupIssue(split, context: sharedLeft)?.contains("only 1 Standard hotend") == true)
        XCTAssertEqual(G.groupAssignmentIssue(2, to: 4, context: sharedLeft), "TPU prints only on the right nozzle.")
        var value = context(mode: .customNozzles)
        value.selection.filamentNozzleMap = [10, 20, 20]
        XCTAssertNil(G.flow(for: 1, on: G.left, context: value), "A separate new left group exceeds capacity")
        let joinLeft = try XCTUnwrap(G.assigningGroup(1, to: 10, context: value))
        XCTAssertEqual(joinLeft.filamentMap, [1, 1, 2])
        XCTAssertEqual(joinLeft.filamentNozzleMap, [10, 10, 20])
        XCTAssertNil(G.nozzleGroupIssue(joinLeft, context: value), "Explicitly sharing the existing left group is feasible")
        var mixed = value.selection; mixed.filamentNozzleMap = [20, 20, 20]
        XCTAssertEqual(G.nozzleGroupIssue(mixed, context: value), "A nozzle group can use only one side and hotend type.")
    }

    func testFlowChangesSplitOnlyTheMovedFilamentAndDoNotOverflowImportedIDs() throws {
        var value = context(mode: .customNozzles, map: [2, 2, 2])
        value.selection.filamentNozzleMap = [Int(Int32.max), 0, Int(Int32.max)]
        let high = G.choosingHotend(0, flow: 1, context: value)
        XCTAssertEqual(high.filamentVolumeMap, [1, 0, 0])
        XCTAssertEqual(high.filamentNozzleMap[1], 0)
        XCTAssertEqual(high.filamentNozzleMap[2], Int(Int32.max))
        XCTAssertNotEqual(high.filamentNozzleMap[0], Int(Int32.max))
        XCTAssertNil(G.nozzleGroupIssue(high, context: value))
        let invalid = G.choosingHotend(1, flow: 1, context: value)
        XCTAssertTrue(G.nozzleGroupIssue(invalid, context: value)?.contains("can't print") == true)
        var malformed = value.selection; malformed.filamentNozzleMap = [0]
        XCTAssertNotNil(G.nozzleGroupIssue(malformed, context: value))
        malformed = value.selection; malformed.filamentNozzleMap[0] = -1
        XCTAssertNotNil(G.nozzleGroupIssue(malformed, context: value))
    }

    func testVortekHotendsAreTheOnesThatExist() {
        var withPrinter = context()
        withPrinter.rightHotends = [
            G.Hotend(position: "Toolhead", flow: 0, diameter: 0.4, material: "Hardened Steel"),
            G.Hotend(position: "Rack 1", flow: 1, diameter: 0.4, material: "Hardened Steel"),
            G.Hotend(position: "Rack 3", flow: 1, diameter: 0.4, material: "Hardened Steel"),
            G.Hotend(position: "Rack 4", flow: 0, diameter: 0.6, material: "Hardened Steel"),
            G.Hotend(position: "Rack 5", flow: nil, diameter: 0.4, material: nil)]
        let options = G.hotendOptions(withPrinter)
        XCTAssertEqual(options.map(\.title), ["Standard · 0.4 mm", "High Flow · 0.4 mm", "Standard · 0.6 mm"])
        XCTAssertEqual(options[1].detail, "Rack 1, Rack 3 · Hardened Steel")
        XCTAssertNil(G.hotendIssue(options[1], filament: 0, context: withPrinter))
        XCTAssertEqual(G.hotendIssue(options[2], filament: 0, context: withPrinter), "This hotend is 0.6 mm; the project uses 0.4 mm.")
        XCTAssertEqual(G.hotendIssue(options[1], filament: 1, context: withPrinter), "Generic PETG can't print with a 0.4 mm High Flow nozzle.")
        let setup = G.hotendOptions(context())
        XCTAssertEqual(setup.map(\.flow), [0, 1], "Without a printer: the hotends set up in Print setup")
        XCTAssertEqual(setup[1].detail, "4 set up in Print setup")
        let tpuHF = G.HotendOption(flow: 3, diameter: 0.4, material: nil, positions: ["Rack 2"], setupCount: nil)
        XCTAssertEqual(G.hotendIssue(tpuHF, filament: 2, context: withPrinter), "Choose TPU High Flow in Print setup.")
    }

    func testCurrentHotendPresentationSkipsMismatchedDiameterBeforeCurrentFlow() {
        var value = context(map: [2, 2, 2])
        value.rightHotends = [
            G.Hotend(position: "Rack 1", flow: 0, diameter: 0.2, material: "Hardened Steel"),
            G.Hotend(position: "Toolhead", flow: 0, diameter: 0.4, material: "Hardened Steel")]
        let original = value.selection
        let options = G.hotendOptions(value)
        let presentation = G.hotendMenuPresentation(G.filaments(value)[0], options: options, context: value)

        XCTAssertEqual(presentation.value, "Standard · 0.4 mm")
        XCTAssertEqual(presentation.currentOptionID, options[1].id)
        XCTAssertFalse(presentation.isCurrent(options[0]), "The blocked diameter must not show a current checkmark")
        XCTAssertTrue(presentation.isCurrent(options[1]))
        XCTAssertEqual(G.hotendIssue(options[0], filament: 0, context: value),
                       "This hotend is 0.2 mm; the project uses 0.4 mm.")
        XCTAssertEqual(value.selection, original, "Presentation must not choose a physical hotend or change routing")
    }

    func testCurrentHotendPresentationExcludesBlockedRowsWithoutSwitchingFlow() {
        var value = context(map: [2, 2, 2], settings: ["required_nozzle_HRC": "40,0,0"])
        value.rightHotends = [
            G.Hotend(position: "Rack 1", flow: 0, diameter: 0.4, material: "Stainless Steel"),
            G.Hotend(position: "Rack 2", flow: 1, diameter: 0.4, material: "Hardened Steel")]
        let original = value.selection
        let options = G.hotendOptions(value)
        XCTAssertEqual(G.hotendIssue(options[0], filament: 0, context: value),
                       "This filament needs a harder hotend than stainless steel.")
        XCTAssertNil(G.hotendIssue(options[1], filament: 0, context: value), "Another flow is valid but is not the stored flow")
        let presentation = G.hotendMenuPresentation(G.filaments(value)[0], options: options, context: value)
        XCTAssertEqual(presentation.value, "Standard", "Missing eligible current options retain only the logical flow label")
        XCTAssertNil(presentation.currentOptionID)
        XCTAssertTrue(options.allSatisfy { !presentation.isCurrent($0) })
        XCTAssertEqual(value.selection, original)

        value.rightHotends?.append(G.Hotend(position: "Rack 3", flow: 0, diameter: 0.4, material: "Hardened Steel"))
        let eligibleOptions = G.hotendOptions(value)
        let eligible = G.hotendMenuPresentation(G.filaments(value)[0], options: eligibleOptions, context: value)
        XCTAssertEqual(eligible.currentOptionID, eligibleOptions[2].id,
                       "A later eligible same-flow option supersedes the earlier blocked material")
        XCTAssertEqual(eligible.value, "Standard · 0.4 mm")
        XCTAssertEqual(eligibleOptions.filter { eligible.isCurrent($0) }.count, 1)
        XCTAssertEqual(value.selection, original)
    }

    func testCurrentHotendPresentationUsesOneFullIdentityAfterOptionDeduplication() {
        var value = context(map: [2, 2, 2])
        value.rightHotends = [
            G.Hotend(position: "Rack 2", flow: 0, diameter: 0.4, material: "Hardened Steel"),
            G.Hotend(position: "Rack 1", flow: 0, diameter: 0.4, material: "Tungsten Carbide"),
            G.Hotend(position: "Rack 4", flow: 0, diameter: 0.4, material: "Hardened Steel")]
        let options = G.hotendOptions(value)
        XCTAssertEqual(options.count, 2, "Identical type/size/material groups combine their physical positions")
        XCTAssertEqual(options[0].positions, ["Rack 2", "Rack 4"])
        XCTAssertEqual(options[0].title, options[1].title)
        XCTAssertNotEqual(options[0].id, options[1].id, "Materials may share the same display title")
        XCTAssertTrue(options.allSatisfy { G.hotendIssue($0, filament: 0, context: value) == nil })
        let presentation = G.hotendMenuPresentation(G.filaments(value)[0], options: options, context: value)
        XCTAssertEqual(presentation.currentOptionID, options[0].id, "Existing report order supplies one representative")
        XCTAssertEqual(options.filter { presentation.isCurrent($0) }.map(\.id), [options[0].id])
        XCTAssertEqual(presentation.value, "Standard · 0.4 mm")
    }

    func testCurrentHotendPresentationFallsBackWhenStoredFlowIsAbsent() {
        var value = context(map: [2, 2, 2], flows: [1, 0, 0])
        value.rightHotends = [G.Hotend(position: "Toolhead", flow: 0, diameter: 0.4, material: "Hardened Steel")]
        let options = G.hotendOptions(value)
        XCTAssertNil(G.hotendIssue(options[0], filament: 0, context: value))
        let presentation = G.hotendMenuPresentation(G.filaments(value)[0], options: options, context: value)
        XCTAssertEqual(presentation.value, "High Flow")
        XCTAssertNil(presentation.currentOptionID)
        XCTAssertFalse(presentation.isCurrent(options[0]), "A valid different flow is not current")
    }

    func testCurrentHotendPresentationUsesPrintSetupWithoutInventingRackSelection() {
        let value = context(map: [2, 2, 2])
        let options = G.hotendOptions(value)
        XCTAssertTrue(options.allSatisfy { $0.positions.isEmpty })
        XCTAssertEqual(options[0].setupCount, 2)
        let presentation = G.hotendMenuPresentation(G.filaments(value)[0], options: options, context: value)
        XCTAssertEqual(presentation.value, "Standard · 0.4 mm")
        XCTAssertEqual(options.filter { presentation.isCurrent($0) }.map(\.id), [options[0].id])
    }

    func testCurrentHotendPresentationPreservesExistingUnknownMetadataPolicy() {
        var value = context(map: [2, 2, 2])
        value.rightHotends = [G.Hotend(position: "Toolhead", flow: 0, diameter: nil, material: nil)]
        let options = G.hotendOptions(value)
        XCTAssertNil(G.hotendIssue(options[0], filament: 0, context: value))
        let presentation = G.hotendMenuPresentation(G.filaments(value)[0], options: options, context: value)
        XCTAssertEqual(presentation.value, "Standard")
        XCTAssertEqual(presentation.currentOptionID, options[0].id,
                       "Presentation follows the existing issue policy; it does not invent a new unknown-data gate")
    }

    func testMachineFilamentsArePerNozzleAndSkipUnknownSpools() {
        let slots = [
            StudioPrinterSyncSlot(amsID: 0, trayID: 1, physicalExtruderID: 1, filamentID: "GFG99", presetID: "", material: "PETG", color: "#202020FF"),
            StudioPrinterSyncSlot(amsID: 128, trayID: 0, physicalExtruderID: 0, filamentID: "", presetID: "", material: "TPU", color: "#FF0000"),
            StudioPrinterSyncSlot(amsID: 1, trayID: 0, physicalExtruderID: 0, filamentID: "", presetID: "", material: "", color: "#00FF00")]
        let result = G.machineFilaments(slots, catalog: context().catalog)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].count, 1, "Physical 1 is the left nozzle")
        XCTAssertEqual(result[0][0]["tray"] as? String, "A2")
        XCTAssertEqual(result[0][0]["type"] as? String, "PETG")
        XCTAssertEqual(result[0][0]["support"] as? Bool, false)
        XCTAssertEqual(result[1].count, 1, "A spool without a material is skipped")
        XCTAssertEqual(result[1][0]["tray"] as? String, "HT-A")
        XCTAssertTrue(G.machineFilaments([], catalog: context().catalog).isEmpty)
    }

    func testEstimatesParseAndCompare() {
        let ready = G.estimateState(["available": true, "seconds": 4800, "flush_g": 12, "flush_changes": 9, "filament_changes": 10, "sides": [1, 2, 0]])
        guard case .ready(let before) = ready else { return XCTFail("Not ready") }
        XCTAssertEqual(before.sides, [1, 2, 0])
        let after = G.Estimate(seconds: 4080, flushGrams: 9, flushChanges: 6, filamentChanges: 7, sides: [1, 1, 0])
        XCTAssertEqual(G.difference(after, from: before), "−12 min · −3 g flush")
        XCTAssertEqual(G.difference(before, from: before), "Same time and flush")
        XCTAssertEqual(G.difference(G.Estimate(seconds: 9000, flushGrams: 12, flushChanges: 0, filamentChanges: 0, sides: []), from: before),
                       "+1 h 10 min · ±0 g flush")
        XCTAssertEqual(G.spokenDifference(after, from: before), "12 minutes shorter, 3 grams less flush than before")
        XCTAssertEqual(G.duration(4800), "1 h 20 min")
        XCTAssertEqual(G.estimateState(["available": false, "reason": "Plate 1 is empty. Add objects to it or choose another plate to slice."]),
                       .unavailable("Add a model to this plate to see time and flush."))
        XCTAssertEqual(G.estimateState(["available": true]), .unavailable("No estimate for this grouping."))
    }

    func testSideTitlesComeFromTheDesktopLayout() {
        XCTAssertEqual(G.sideTitle(1, printerModel: "Bambu Lab H2C"), "Left")
        XCTAssertEqual(G.sideTitle(2, printerModel: "Bambu Lab H2C"), "Right")
        XCTAssertEqual(G.sideTitle(2, printerModel: "Unknown"), "Right")
        XCTAssertEqual(G.nozzleTypeName("hardened_steel"), "hardened steel")
    }

    /// The sidebar's grouping row says which filament numbers print on which nozzle, in words.
    @MainActor func testSummaryNamesTheSidesWithFilamentNumbers() {
        func filament(_ index: Int, side: Int) -> G.Filament {
            G.Filament(index: index, name: "PLA", type: "PLA", color: "#FFFFFF", side: side, flow: 0)
        }
        XCTAssertEqual(StudioNozzleGroupingSummary.sidesText([filament(0, side: G.right), filament(1, side: G.right), filament(3, side: G.left)],
                                                             printerModel: "Bambu Lab H2C"), "Left 4 · Right 1, 2")
        XCTAssertEqual(StudioNozzleGroupingSummary.sidesText([filament(0, side: G.right)], printerModel: "Bambu Lab H2C"), "Left none · Right 1")
    }
}
