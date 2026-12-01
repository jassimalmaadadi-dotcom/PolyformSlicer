import XCTest
import SwiftUI
import UIKit
@testable import Studio

final class StudioProfileBrowserTests: XCTestCase {
    func testCatalogKeepsAuthoritativeIdentityAndPrinterVariantMetadata() {
        let catalog = ProfileCatalogState([
            "printers": [["name": "machine 0.4", "alias": "Display machine", "system": true,
                          "vendor": "BBL", "printer_model": "Machine", "printer_variant": "0.4",
                          "default_print_profile": "quality-default", "default_filaments": ["material-default"],
                          "nozzle_diameters": [0.4, 0.4]]],
            "filaments": [["name": "Generic PLA @machine", "alias": "Generic PLA", "compatible": false]]
        ])
        let printer = catalog.printers[0]
        XCTAssertEqual(printer.id, "machine 0.4")
        XCTAssertEqual(printer.displayName, "Display machine")
        XCTAssertEqual(printer.printerGroupID, "model:Machine")
        XCTAssertEqual(printer.nozzleLabel, "0.4 mm nozzle")
        XCTAssertEqual(printer.nozzleCount, 2)
        XCTAssertEqual(printer.defaultProcess, "quality-default")
        XCTAssertEqual(printer.defaultFilaments, ["material-default"])
        XCTAssertEqual(printer.vendor, "BBL")
        XCTAssertEqual(catalog.filaments[0].originTitle, "Presets", "Missing origin metadata must not invent system or user ownership.")
        XCTAssertFalse(catalog.filaments[0].compatible)
        XCTAssertEqual(catalog.filaments[0].name, "Generic PLA @machine")
        XCTAssertEqual(catalog.filaments[0].displayName, "Generic PLA")
    }

    func testOnlySystemModelsDeduplicateAndUnknownVariantsKeepTheirExactLabel() {
        var first = StudioPreset(name: "Machine 0.4", alias: "", compatible: true, system: true, printerModel: "Machine", printerVariant: "0.4")
        var second = StudioPreset(name: "Machine 0.6", alias: "", compatible: true, system: true, printerModel: "Machine", printerVariant: "0.6")
        XCTAssertEqual(first.printerGroupID, second.printerGroupID)
        second.system = false; second.origin = .user
        XCTAssertNotEqual(first.printerGroupID, second.printerGroupID, "A custom preset is an individual choice, even if it derives from the same model.")
        XCTAssertEqual(second.originTitle, "User presets", "Desktop's groups: user, project and system presets")
        second.origin = .project
        XCTAssertEqual(second.originTitle, "Project presets")
        first.printerVariant = "Special variant"
        XCTAssertEqual(first.nozzleLabel, "Special variant")
        first.printerVariant = ""
        XCTAssertEqual(first.nozzleLabel, first.name)
    }

    func testMachineChangeRetainsExactCompatibleProfilesAndMaterialSlotOrder() {
        var previous = ProfileCatalogState()
        previous.filaments = [preset("PLA-old", "PLA"), preset("PETG-old", "PETG")]
        var choices = ProfileCatalogState()
        choices.filaments = [preset("PLA-old", "PLA"), preset("PLA-new", "PLA"), preset("PETG-new", "PETG")]
        XCTAssertEqual(StudioProfileChoice.materials(["PETG-old", "PLA-old", "PETG-old"], previous: previous, choices: choices),
                       ["PETG-new", "PLA-old", "PETG-new"], "Exact compatible IDs win over alias matches, and repeated slots remain distinct.")
    }

    func testAmbiguousOrMissingAliasesRemainForReviewInsteadOfSubstitutingMaterial() {
        var previous = ProfileCatalogState()
        previous.filaments = [preset("old", "PLA"), preset("unaliased", "")]
        var choices = ProfileCatalogState()
        choices.filaments = [preset("new-a", "PLA"), preset("new-b", "PLA"), preset("unrelated", "")]
        XCTAssertEqual(StudioProfileChoice.materials(["old", "unaliased", "missing", ""], previous: previous, choices: choices),
                       ["old", "unaliased", "missing", ""])
        choices.filaments[1] = preset("new-b", "PLA", compatible: false)
        XCTAssertEqual(StudioProfileChoice.materials(["old"], previous: previous, choices: choices), ["new-a"])
    }

    func testProcessUsesExactCompatibleIdentityThenUniqueAliasThenMachineDefault() {
        var previous = ProfileCatalogState()
        previous.processes = [preset("old-standard", "Standard")]
        var choices = ProfileCatalogState()
        choices.printers = [StudioPreset(name: "new-printer", alias: "", compatible: true, defaultProcess: "default-quality")]
        choices.processes = [preset("new-standard", "Standard"), preset("default-quality", "Default")]
        XCTAssertEqual(StudioProfileChoice.process(for: "new-printer", current: "old-standard", previous: previous, choices: choices), "new-standard")
        choices.processes.insert(preset("old-standard", "Standard"), at: 0)
        XCTAssertEqual(StudioProfileChoice.process(for: "new-printer", current: "old-standard", previous: previous, choices: choices), "old-standard")
        choices.processes = [preset("default-quality", "Default")]
        XCTAssertEqual(StudioProfileChoice.process(for: "new-printer", current: "old-standard", previous: previous, choices: choices), "default-quality")
        choices.processes = [preset("default-quality", "Default", compatible: false), preset("arbitrary-first", "Fine")]
        XCTAssertEqual(StudioProfileChoice.process(for: "new-printer", current: "old-standard", previous: previous, choices: choices), "", "An incompatible or missing default must not pick an arbitrary quality profile.")
    }

    func testMixedFlowSelectionSerializesAndReadsEveryOrderedAssignment() throws {
        var selection = ProfileSelection()
        selection.filaments = ["Generic PLA", "Bambu PLA Basic"]
        try selection.readMappings(from: ["filament_map": "2,2", "filament_volume_map": "0,1", "nozzle_volume_type": "Standard,Hybrid",
            "extruder_nozzle_stats": "Standard#1;\"Standard#2|High Flow#4\""])
        XCTAssertEqual(selection.filamentMap, [2, 2])
        XCTAssertEqual(selection.filamentVolumeMap, [0, 1])
        XCTAssertEqual(selection.nozzleConfiguration, [[StudioNozzleCount(volumeType: 0, count: 1)],
            [StudioNozzleCount(volumeType: 0, count: 2), StudioNozzleCount(volumeType: 1, count: 4)]])
        XCTAssertEqual(selection.commandValue["filament_volume_map"] as? [Int], [0, 1])
        let data = try JSONSerialization.data(withJSONObject: selection.commandValue)
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(encoded["nozzle_configuration"] as? [[[String: Int]]],
                       [[ ["volume_type": 0, "count": 1] ], [["volume_type": 0, "count": 2], ["volume_type": 1, "count": 4]]])
    }

    func testMalformedOrUnknownImportedMappingCannotBecomeDefaultFlow() {
        let original = ProfileSelection()
        for settings in [
            ["nozzle_volume_type": "Standard,Standard", "filament_map": "1", "filament_volume_map": "", "extruder_nozzle_stats": "Standard#1;Standard#6"],
            ["nozzle_volume_type": "Standard,Standard", "filament_map": "1,2", "filament_volume_map": "0", "extruder_nozzle_stats": "Standard#1;Standard#6"],
            ["nozzle_volume_type": "Standard,Standard", "filament_map": "1", "filament_volume_map": "x", "extruder_nozzle_stats": "Standard#1;Standard#6"],
            ["nozzle_volume_type": "Standard,Standard", "filament_map": "1", "filament_volume_map": "0", "extruder_nozzle_stats": "Future Flow#1;Standard#6"],
            ["nozzle_volume_type": "Standard,Standard", "filament_map": "1", "filament_volume_map": "0", "extruder_nozzle_stats": "Standard#-1;Standard#6"]
        ] {
            var selection = original
            XCTAssertThrowsError(try selection.readMappings(from: settings))
            XCTAssertEqual(selection, original, "Mapping decoding must be atomic.")
        }
    }

    func testDesktopZeroCountsRetainHybridAndInactiveModes() throws {
        var selection = ProfileSelection()
        selection.filaments = ["PLA", "PLA"]
        try selection.readMappings(from: ["filament_map": "1,2", "filament_volume_map": "0,0",
            "nozzle_volume_type": "Standard,Hybrid", "extruder_max_nozzle_count": "1,6",
            "extruder_nozzle_stats": "Standard#1;\"Standard#6|High Flow#0|E3D High Flow#0\""])
        XCTAssertEqual(selection.nozzleVolumeTypes, [0, 2])
        XCTAssertEqual(selection.nozzleConfiguration[1].map(\.count), [6, 0, 0])
        XCTAssertEqual(selection.commandValue["nozzle_volume_types"] as? [Int], [0, 2])
        XCTAssertNil(StudioProfileChoice.nozzleIssue(selection, printer: mappingCatalog().printers[0]))
        try selection.readMappings(from: ["filament_map": "2,2", "filament_volume_map": "1,1",
            "nozzle_volume_type": "Standard,High Flow", "extruder_max_nozzle_count": "1,6",
            "extruder_nozzle_stats": "\"Standard#0|High Flow#0\";\"High Flow#6\""])
        XCTAssertEqual(selection.nozzleVolumeTypes, [0, 1])
        XCTAssertEqual(selection.nozzleConfiguration[0].map(\.count), [0, 0])
        XCTAssertNil(StudioProfileChoice.nozzleIssue(selection, printer: mappingCatalog().printers[0]))
        XCTAssertThrowsError(try selection.readMappings(from: ["filament_map": "2,2", "filament_volume_map": "0,1",
            "nozzle_volume_type": "Standard,Hybrid", "extruder_nozzle_stats": "Standard#0;\"Standard#2|High Flow#4\""]))
        XCTAssertEqual(selection.nozzleVolumeTypes, [0, 1], "Unsafe imported routing must not partially replace the valid selection.")
    }

    func testLegacyMissingCountsKeepConcreteFlowAndRejectUnspecifiedHybrid() throws {
        var selection = ProfileSelection()
        try selection.readMappings(from: ["filament_map": "2", "filament_volume_map": "1", "nozzle_volume_type": "Standard,High Flow",
                                          "extruder_nozzle_stats": ""])
        XCTAssertEqual(selection.filamentVolumeMap, [1])
        XCTAssertEqual(selection.nozzleVolumeTypes, [0, 1])
        XCTAssertEqual(selection.nozzleConfiguration, [[StudioNozzleCount(volumeType: 0, count: 1)], [StudioNozzleCount(volumeType: 1, count: 1)]])
        let saved = selection
        XCTAssertThrowsError(try selection.readMappings(from: ["filament_map": "2", "filament_volume_map": "1", "nozzle_volume_type": "Standard,Hybrid"]))
        XCTAssertEqual(selection, saved)
        XCTAssertThrowsError(try selection.readMappings(from: ["filament_map_mode": "Manual", "filament_map": "1", "filament_volume_map": "1", "nozzle_volume_type": "Standard,High Flow"]))
        XCTAssertEqual(selection, saved, "A concrete legacy mode cannot silently satisfy a different material flow.")
    }

    func testResolvedVariantIdentityChecksRejectFallbackAndAllowExtraUnusedRows() throws {
        var selection = ProfileSelection()
        selection.filaments = ["PLA", "PLA"]
        let variants = "\"Direct Drive Standard\";\"Direct Drive High Flow\""
        let settings = ["filament_map_mode": "Manual", "filament_map": "1,2", "filament_volume_map": "0,1", "nozzle_volume_type": "Standard,High Flow",
            "extruder_nozzle_stats": "Standard#1;\"High Flow#6\"", "extruder_type": "Direct Drive,Direct Drive",
            "filament_extruder_variant": variants, "filament_self_index": "1,2",
            "printer_extruder_id": "1,2", "printer_extruder_variant": variants,
            "print_extruder_id": "1,2", "print_extruder_variant": variants]
        try selection.readMappings(from: settings)
        let valid = selection
        for (key, value) in [("filament_volume_map", "1,1"),
                             ("filament_extruder_variant", "\"Direct Drive Standard\";\"Direct Drive Standard\""),
                             ("print_extruder_variant", "\"Direct Drive Standard\";\"Direct Drive Standard\""),
                             ("printer_extruder_id", "2,1"), ("print_extruder_id", "1,bad,2"),
                             ("filament_self_index", "2,1"), ("extruder_type", "Direct Drive,Future Extruder")] {
            var invalid = settings; invalid[key] = value
            XCTAssertThrowsError(try selection.readMappings(from: invalid), key)
            XCTAssertEqual(selection, valid, "Rejected identity reads must remain atomic: \(key)")
        }
        var extra = settings
        extra["printer_extruder_id"] = "1,2,1"
        extra["printer_extruder_variant"] = variants + ";\"Direct Drive E3D High Flow\""
        try selection.readMappings(from: extra)
        XCTAssertEqual(selection, valid, "Unused extra variant rows must not rewrite material routing.")
    }

    func testFlowCapabilityComesFromCatalogAndRequiresReviewAfterPrinterChange() {
        let choices = mappingCatalog()
        let printer = choices.printers[0]
        XCTAssertEqual(printer.nozzleCapabilities[0].flows.map(\.value), [0, 1, 5])
        XCTAssertEqual(printer.nozzleCapabilities[1].flows.map(\.value), [0, 1])
        XCTAssertFalse(printer.nozzleCapabilities.flatMap(\.flows).contains { $0.value == 3 }, "TPU High Flow is not advertised by this H2C profile.")
        var selection = ProfileSelection()
        selection.filamentMapMode = .custom
        selection.filaments = ["PLA"]
        selection.filamentMap = [2]; selection.filamentVolumeMap = [1]
        selection.nozzleConfiguration[1] = [StudioNozzleCount(volumeType: 1, count: 6)]
        selection.nozzleVolumeTypes = [0, 1]
        XCTAssertNil(StudioProfileChoice.nozzleIssue(selection, printer: printer))
        XCTAssertNil(StudioProfileChoice.materialIssue(selection, index: 0, choices: choices))
        let old = selection
        let single = StudioPreset(name: "single", alias: "", compatible: true,
            nozzleCapabilities: [StudioNozzleCapability(logicalExtruder: 1, maximumCount: 1, defaultVolumeType: 0,
                flows: [StudioNozzleFlow(value: 0, label: "Standard", variant: "Direct Drive Standard")])])
        XCTAssertNotNil(StudioProfileChoice.nozzleIssue(selection, printer: single))
        XCTAssertEqual(selection, old, "Validation must not clamp logical extruders, drop flow, or rewrite counts.")
        selection.filamentVolumeMap = [3]
        XCTAssertNotNil(StudioProfileChoice.materialIssue(selection, index: 0, choices: choices))
        selection = old; selection.nozzleConfiguration[1].append(StudioNozzleCount(volumeType: 0, count: 1))
        XCTAssertNotNil(StudioProfileChoice.nozzleIssue(selection, printer: printer), "Combined count must stay within six.")
    }

    func testMaterialCompatibilityRequiresTheExactConfiguredFlowVariant() {
        var choices = mappingCatalog()
        var selection = ProfileSelection()
        selection.filamentMapMode = .custom
        selection.filaments = ["PLA"]; selection.filamentMap = [2]; selection.filamentVolumeMap = [1]
        selection.nozzleConfiguration[1] = [StudioNozzleCount(volumeType: 1, count: 6)]
        selection.nozzleVolumeTypes = [0, 1]
        XCTAssertNil(StudioProfileChoice.materialIssue(selection, index: 0, choices: choices))
        choices.filaments[0].filamentExtruderVariants = ["Direct Drive Standard"]
        XCTAssertNotNil(StudioProfileChoice.materialIssue(selection, index: 0, choices: choices),
                        "Printer/process compatibility alone must not substitute a Standard flow material variant.")
        selection.filamentVolumeMap = []
        XCTAssertNotNil(StudioProfileChoice.materialIssue(selection, index: 0, choices: choices))
    }

    func testGroupingModeAndImportedIndividualNozzleIdentityRemainDistinct() throws {
        var selection = ProfileSelection()
        selection.filaments = ["PLA", "PLA"]
        let settings = ["filament_map_mode": "Nozzle Manual", "filament_map": "2,2", "filament_volume_map": "0,1",
            "filament_nozzle_map": "7,9", "nozzle_volume_type": "Standard,Hybrid", "extruder_nozzle_stats": "Standard#1;\"Standard#2|High Flow#4\""]
        try selection.readMappings(from: settings)
        XCTAssertEqual(selection.filamentMapMode, .customNozzles)
        XCTAssertEqual(selection.filamentNozzleMap, [7, 9])
        XCTAssertEqual(selection.commandValue["filament_map_mode"] as? String, "Nozzle Manual")
        XCTAssertEqual(selection.commandValue["filament_nozzle_map"] as? [Int], [7, 9])
        let baseline = selection
        for bad in ["7", "7,7", "-1,9"] {
            var invalid = settings; invalid["filament_nozzle_map"] = bad
            XCTAssertThrowsError(try selection.readMappings(from: invalid))
            XCTAssertEqual(selection, baseline)
        }
        var automatic = settings; automatic["filament_map_mode"] = "Auto For Flush"
        automatic["filament_map"] = "1,1"; automatic["filament_volume_map"] = "1,1"
        try selection.readMappings(from: automatic)
        XCTAssertEqual(selection.filamentMapMode, .automatic)
        XCTAssertEqual(selection.filamentMap, [1, 1], "Automatic seed assignments are preserved even when the optimizer will change them.")
        var manual = automatic; manual["filament_map_mode"] = "Manual"
        XCTAssertThrowsError(try selection.readMappings(from: manual))
    }

    func testCompletedRoutingUsesActualGroupsAndRequiresVerifiedCustomResult() throws {
        var value: [String: Any] = ["mode": "Auto For Flush", "checked_extrusion_moves": 420,
            "completed": [["material": 1, "nozzles": [["logical_extruder": 2, "volume_type": 1, "nozzle_group": 4]]]],
            "differs_from_authoring_seeds": true]
        let auto = try StudioCompletedRouting(value)
        XCTAssertTrue(auto.differsFromSeeds)
        XCTAssertEqual(auto.materials[0].nozzles[0].extruder, 2)
        XCTAssertEqual(auto.materials[0].nozzles[0].flow, 1)
        value["mode"] = "Manual"
        XCTAssertThrowsError(try StudioCompletedRouting(value))
        value["manual_assignments_verified"] = true
        XCTAssertTrue(try StudioCompletedRouting(value).manualVerified)
        value["checked_extrusion_moves"] = 0
        XCTAssertThrowsError(try StudioCompletedRouting(value))
    }

    func testCompletedFilamentSequencePreservesRepeatedProcessorOrderAndRejectsMalformedIDs() throws {
        var value: [String: Any] = ["mode": "Auto For Flush", "checked_extrusion_moves": 420,
            "completed": [["material": 1, "nozzles": [["logical_extruder": 2, "volume_type": 0, "nozzle_group": 0]]]]]
        XCTAssertNil(try StudioCompletedRouting(value).filamentSequence, "Old saved slices require another slice before mapping")
        value["filament_sequence"] = [2, 0, 2, 1, 0]
        XCTAssertEqual(try StudioCompletedRouting(value).filamentSequence, [2, 0, 2, 1, 0])
        let malformed: [[Any]] = [[true], [-1], [32], [0.5], ["0"], [Double.infinity]]
        for invalid in malformed {
            value["filament_sequence"] = invalid
            XCTAssertThrowsError(try StudioCompletedRouting(value), "\(invalid)")
        }
    }


    func testFilamentProjectionMatchesPriorBrowserAcrossCatalogueAndDraftInputs() {
        let catalog = projectionCatalog()
        let draft = projectionDraft()
        var cases: [StudioProfileFilamentProjection.Key] = []
        for mode in StudioFilamentMappingMode.allCases {
            for slot in [0,1] {
                for query in ["", "POLY", "alias 11", "PETG", "preset-0007"] {
                    for unsupported in [false,true] {
                        var selection = draft; selection.filamentMapMode = mode
                        cases.append(.init(draft: selection,material: slot,query: query,
                            vendor: "eSUN",type: "PLA",showUnsupported: unsupported))
                    }
                }
            }
        }
        // Invalid/incomplete assignments fail closed, including the selected
        // unsupported preset which remains visible for repair.
        let incomplete: [(inout ProfileSelection) -> Void] = [
            { $0.printer = "missing" }, { $0.filamentMap = [] }, { $0.filamentMap = [0,9] },
            { $0.filamentVolumeMap = [] }, { $0.filamentVolumeMap = [5,5] },
            { $0.nozzleConfiguration = [] }, { $0.nozzleConfiguration[1][0].count = 0 },
            { $0.filaments = [] }
        ]
        for change in incomplete {
            var selection = draft; selection.filamentMapMode = .custom; change(&selection)
            cases.append(.init(draft: selection,material: 0,query: "",vendor: "",type: "",showUnsupported: false))
        }
        for key in cases { assertProjection(catalog, key: key) }
        XCTAssertTrue(StudioProfileFilamentProjection.make(catalog: catalog,key: .init(draft: draft,material: 0,query: "",vendor: "",type: "",showUnsupported: false)).filtered
            .contains { $0.name == draft.filaments[0] }, "The selected incompatible row remains available for repair")
    }

    func testProjectionCacheUsesExactBoundedInputsAndReplacesCatalogueOwner() {
        var catalog = projectionCatalog()
        let owner = StudioProfileBrowserCatalog(catalog), draft = projectionDraft()
        let initial = StudioProfileFilamentProjection.Key(draft: draft,material: 0,query: "",vendor: "",type: "",showUnsupported: false)
        XCTAssertTrue(owner.projection(for: initial).built)
        for _ in 0..<50 { XCTAssertFalse(owner.projection(for: initial).built) }
        let changes: [(inout ProfileSelection) -> Void] = [
            { $0.printer += " new" }, { $0.process += " new" }, { $0.filaments[0] = "preset-0008" },
            { $0.filamentMap[0] = 2 }, { $0.filamentVolumeMap[0] = 1 }, { $0.filamentMapMode = .custom },
            { $0.filamentNozzleMap[0] = 2 }, { $0.nozzleVolumeTypes[0] = 1 },
            { $0.nozzleConfiguration[0][0].count = 0 }, { $0.bedType += " new" }
        ]
        for change in changes {
            var changed = draft; change(&changed)
            let key = StudioProfileFilamentProjection.Key(draft: changed,material: 0,query: "",vendor: "",type: "",showUnsupported: false)
            XCTAssertTrue(owner.projection(for: key).built)
            XCTAssertFalse(owner.projection(for: key).built)
            assertProjection(catalog,key: key)
            XCTAssertTrue(owner.projection(for: initial).built, "Only the current result is retained")
        }
        for key in [
            StudioProfileFilamentProjection.Key(draft: draft,material: 1,query: "",vendor: "",type: "",showUnsupported: false),
            .init(draft: draft,material: 0,query: "eSUN",vendor: "",type: "",showUnsupported: false),
            .init(draft: draft,material: 0,query: "",vendor: "eSUN",type: "",showUnsupported: false),
            .init(draft: draft,material: 0,query: "",vendor: "",type: "PETG",showUnsupported: false),
            .init(draft: draft,material: 0,query: "",vendor: "",type: "",showUnsupported: true),
            .init(draft: draft,material: 0,query: "",vendor: "",type: "",showUnsupported: false,localeIdentifier: "tr_TR")
        ] {
            XCTAssertTrue(owner.projection(for: key).built)
            XCTAssertFalse(owner.projection(for: key).built)
            assertProjection(catalog,key: key)
        }
        let previous = owner.projection(for: initial).value.filtered.map(\.name)
        // Catalogue IDs/count are unchanged: compatibility/alias/vendor/origin
        // changes still invalidate when a reload installs the new snapshot.
        catalog.filaments[1] = StudioPreset(name: catalog.filaments[1].name,alias: "changed",compatible: false,
                                           filamentVendor: "new vendor",origin: .user)
        XCTAssertEqual(owner.projection(for: initial).value.filtered.map(\.name),previous)
        let replacement = StudioProfileBrowserCatalog(catalog)
        XCTAssertNotEqual(replacement.id,owner.id)
        XCTAssertTrue(replacement.projection(for: initial).built)
        assertProjection(catalog,key: initial)
        XCTAssertNotEqual(replacement.projection(for: initial).value.filtered.map(\.name),previous)
    }

    @MainActor func testNativeThirdPartySearchMatchesPriorChoiceOrdering() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = StudioModel(storageRoot: root)
        await model.start(); XCTAssertTrue(model.initialized); XCTAssertNil(model.error)
        let draft = StudioPackageUITestFixture.singleNozzleSetup
        let choices = await model.choices(printer: draft.printer,process: draft.process)
        let catalog = try XCTUnwrap(choices)
        let all = StudioProfileFilamentProjection.make(catalog: catalog,key: .init(draft: draft,material: 0,
            query: "",vendor: "",type: "",showUnsupported: false))
        let thirdParty = try XCTUnwrap(all.filtered.first {
            $0.compatible && !$0.filamentVendor.isEmpty && !["Generic","Bambu Lab","Bambu"].contains($0.filamentVendor)
        }, "The real bundled catalogue must exercise a compatible third-party preset")
        let key = StudioProfileFilamentProjection.Key(draft: draft,material: 0,query: thirdParty.filamentVendor,
            vendor: "Generic",type: "an unrelated saved filter",showUnsupported: false)
        assertProjection(catalog,key: key)
        let owner = StudioProfileBrowserCatalog(catalog)
        XCTAssertTrue(owner.projection(for: key).value.filtered.contains { $0.name == thirdParty.name },
                      "Search spans vendors/types without changing the draft's saved browse filters")
        XCTAssertFalse(owner.projection(for: key).built)
    }

    #if DEBUG || STUDIO_SLICE_RESOURCE_DIAGNOSTICS
    @MainActor func testActualProfileSheetReusesProjectionAcrossUnrelatedModelPublications() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = StudioModel(storageRoot: root)
        await model.start(); XCTAssertTrue(model.initialized); XCTAssertNil(model.error)
        XCTAssertGreaterThan(model.catalog.filaments.count,100, "Use the real catalogue, not a synthetic sheet")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene); window.frame = scene.effectiveGeometry.coordinateSpace.bounds; window.windowLevel = .normal + 1
        var observations: [(UUID,Bool,Bool)] = []
        StudioProfileProjectionDiagnostics.observerForTesting = { owner,catalog,_,built,ready in
            if owner == ObjectIdentifier(model) { observations.append((catalog,built,ready)) }
        }
        defer {
            StudioProfileProjectionDiagnostics.observerForTesting = nil
            window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible()
            try? FileManager.default.removeItem(at: root)
        }
        window.rootViewController = UIHostingController(rootView: StudioProfileSheet(model: model,startingSection: .filament))
        window.makeKeyAndVisible()
        // Wait for the real initial compatibility check, without assuming
        // how many intermediate snapshots SwiftUI elects to render.
        try await waitForProjection { observations.last?.2 == true && !model.busy }
        try await Task.sleep(for: .milliseconds(100))
        let current = try XCTUnwrap(observations.last?.0)
        let builds = observations.filter { $0.0 == current && $0.1 }.count
        XCTAssertEqual(builds,1, "Header, filters and rows share the catalogue projection")
        let lookups = observations.count
        for index in 0..<4 {
            let count = observations.count
            model.status = "Unrelated status \(index)"
            try await waitForProjection { observations.count > count }
        }
        XCTAssertGreaterThan(observations.count,lookups, "Exercise the actual observed sheet's derived getters")
        XCTAssertEqual(observations.last?.0,current)
        XCTAssertEqual(observations.filter { $0.0 == current && $0.1 }.count,builds,
                       "Raw redraws do not rescan/sort thousands of unchanged presets")
    }

    @MainActor private func waitForProjection(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "The actual mounted profile sheet did not refresh")
    }
    #endif

    private func projectionDraft() -> ProfileSelection {
        var draft = ProfileSelection()
        draft.printer = "Bambu Lab H2C 0.4 nozzle"; draft.filaments = ["preset-0007","preset-0008"]
        draft.filamentMap = [1,2]; draft.filamentVolumeMap = [0,1]; draft.filamentNozzleMap = [1,2]
        draft.nozzleConfiguration = [[.init(volumeType: 0,count: 1)], [.init(volumeType: 0,count: 2),.init(volumeType: 1,count: 4)]]
        return draft
    }

    private func projectionCatalog() -> ProfileCatalogState {
        var catalog = mappingCatalog()
        catalog.filaments = (0..<2048).map { index in
            StudioPreset(name: String(format: "preset-%04d",index),alias: "alias \(index/3)",compatible: index % 7 != 0,
                filamentVendor: ["Generic","eSUN","Polymaker",""][index % 4],filamentType: index % 2 == 0 ? "PETG" : "PLA",
                filamentExtruderVariants: index % 3 == 0 ? ["Direct Drive High Flow"] : ["Direct Drive Standard"],
                origin: StudioPresetOrigin.allCases[index % StudioPresetOrigin.allCases.count])
        }
        return catalog
    }

    /// Independent extraction of the previous sheet computations; compare
    /// all ordered UI choices, not merely the new cache's own repeated output.
    private func assertProjection(_ catalog: ProfileCatalogState, key: StudioProfileFilamentProjection.Key,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let draft = key.draft, slot = min(max(0,key.material),max(0,key.draft.filaments.count-1))
        let printer = catalog.printers.first { $0.name == draft.printer }
        var variants: [String] = []
        if draft.filamentMapMode.isAutomatic {
            if let printer {
                for (index,capability) in printer.nozzleCapabilities.enumerated() where draft.nozzleConfiguration.indices.contains(index) {
                    variants += capability.flows.filter { flow in
                        draft.nozzleConfiguration[index].contains { $0.count > 0 && $0.volumeType == flow.value }
                    }.map(\.variant)
                }
            }
        } else if draft.filamentMap.indices.contains(slot), let printer {
            let index = draft.filamentMap[slot]-1
            if printer.nozzleCapabilities.indices.contains(index), draft.nozzleConfiguration.indices.contains(index) {
                let configured = printer.nozzleCapabilities[index].flows.filter { flow in
                    draft.nozzleConfiguration[index].contains { $0.count > 0 && $0.volumeType == flow.value }
                }
                let active = draft.filamentVolumeMap.indices.contains(slot) ? draft.filamentVolumeMap[slot] : -1
                if let flow = configured.first(where: { $0.value == active }) { variants = [flow.variant] }
            }
        }
        func compatible(_ preset: StudioPreset) -> Bool { preset.compatible && variants.contains { preset.filamentExtruderVariants.contains($0) } }
        let selected = draft.filaments.indices.contains(slot) ? draft.filaments[slot] : ""
        let browsable = catalog.filaments.filter { key.showUnsupported || $0.name == selected || compatible($0) }
        let filtered = browsable.filter { preset in
            if !key.query.isEmpty { return [preset.name,preset.alias,preset.filamentVendor,preset.filamentType].contains { $0.localizedCaseInsensitiveContains(key.query) } }
            return (key.vendor.isEmpty || preset.filamentVendor == key.vendor) && (key.type.isEmpty || preset.filamentType == key.type)
        }.sorted { $0.name < $1.name }
        let families = Dictionary(grouping: filtered.filter(compatible),by: { $0.originTitle + "|" + $0.displayName })
            .map { (id: $0.key,title: $0.value[0].displayName,origin: $0.value[0].originTitle,names: $0.value.map(\.name)) }.sorted { $0.title < $1.title }
        let actual = StudioProfileFilamentProjection.make(catalog: catalog,key: key)
        XCTAssertEqual(actual.filtered.map(\.name),filtered.map(\.name),file: file,line: line)
        XCTAssertEqual(actual.vendors,Array(Set(browsable.map(\.filamentVendor).filter { !$0.isEmpty })).sorted(),file: file,line: line)
        XCTAssertEqual(actual.types,Array(Set(browsable.filter { key.vendor.isEmpty || $0.filamentVendor == key.vendor }.map(\.filamentType).filter { !$0.isEmpty })).sorted(),file: file,line: line)
        XCTAssertEqual(actual.unsupported.map(\.name),filtered.filter { !compatible($0) }.map(\.name),file: file,line: line)
        XCTAssertEqual(actual.compatibleCount,filtered.filter(compatible).count,file: file,line: line)
        for origin in StudioPresetOrigin.allCases.map(\.title) {
            XCTAssertEqual(actual.familiesByOrigin[origin]?.map(\.id) ?? [],families.filter { $0.origin == origin }.map(\.id),file: file,line: line)
            XCTAssertEqual(actual.families.filter { $0.origin == origin }.map(\.id),families.filter { $0.origin == origin }.map(\.id),file: file,line: line)
            XCTAssertEqual(actual.families.filter { $0.origin == origin }.map { $0.presets.map(\.name) },families.filter { $0.origin == origin }.map(\.names),file: file,line: line)
        }
    }

    private func mappingCatalog() -> ProfileCatalogState {
        let flow: (Int, String) -> [String: Any] = { ["value": $0, "label": $1, "variant": "Direct Drive " + $1] }
        return ProfileCatalogState([
            "printers": [["name": "Bambu Lab H2C 0.4 nozzle", "nozzle_diameters": [0.4, 0.4],
                "nozzle_capabilities": [
                    ["logical_extruder": 1, "maximum_count": 1, "default_volume_type": 0,
                     "flow_types": [flow(0, "Standard"), flow(1, "High Flow"), flow(5, "E3D High Flow")]],
                    ["logical_extruder": 2, "maximum_count": 6, "default_volume_type": 0,
                     "flow_types": [flow(0, "Standard"), flow(1, "High Flow")]]]]],
            "filaments": [["name": "PLA", "compatible": true,
                           "filament_extruder_variants": ["Direct Drive Standard", "Direct Drive High Flow"]]]])
    }

    private func preset(_ name: String, _ alias: String, compatible: Bool = true) -> StudioPreset {
        StudioPreset(name: name, alias: alias, compatible: compatible)
    }
}

/// Exercises the production native text leaf in a real SwiftUI/UIKit hierarchy.
/// The existing chooser UI audit remains the integration acceptance gate.
@MainActor final class StudioProfileWrappingTextTests: XCTestCase {
    func testEverySwiftUIDynamicTypeSizeMapsToItsNativeCategory() {
        let pairs: [(DynamicTypeSize, UIContentSizeCategory)] = [
            (.xSmall,.extraSmall),(.small,.small),(.medium,.medium),(.large,.large),
            (.xLarge,.extraLarge),(.xxLarge,.extraExtraLarge),(.xxxLarge,.extraExtraExtraLarge),
            (.accessibility1,.accessibilityMedium),(.accessibility2,.accessibilityLarge),
            (.accessibility3,.accessibilityExtraLarge),(.accessibility4,.accessibilityExtraExtraLarge),
            (.accessibility5,.accessibilityExtraExtraExtraLarge)]
        for (size,category) in pairs { XCTAssertEqual(StudioProfileWrappingText.category(for: size),category) }
    }

    func testActualNativeLeavesContainGlyphsWhenSwiftUIOverridesUIKitDynamicType() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first(where: \.isKeyWindow)
        let state = TextState(), window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: TextHost(state: state))
        // Deliberately DIFFERENT from later SwiftUI environment values.
        host.traitOverrides.preferredContentSizeCategory = .large
        window.frame = scene.effectiveGeometry.coordinateSpace.bounds; window.windowLevel = .normal + 1
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKeyAndVisible() }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
        func labels() -> [StudioProfileWrappingText.Label] {
            descendants(window).compactMap { $0 as? StudioProfileWrappingText.Label }
                .sorted { ($0.accessibilityIdentifier ?? "") < ($1.accessibilityIdentifier ?? "") }
        }
        try await wait { labels().count == 3 }
        let original = labels()
        for label in original { label.traitOverrides.preferredContentSizeCategory = .large }
        let sizes: [(DynamicTypeSize,UIContentSizeCategory)] = [
            (.large,.large),(.accessibility2,.accessibilityLarge),(.accessibility5,.accessibilityExtraExtraExtraLarge)]
        for (size,category) in sizes {
            for width: CGFloat in [525.5,280] {
                state.size = size; state.width = width
                let traits = UITraitCollection(preferredContentSizeCategory: category)
                let expectedCaption = UIFont.preferredFont(forTextStyle: .caption1,compatibleWith: traits).pointSize
                let expectedValue = UIFont.preferredFont(forTextStyle: .subheadline,compatibleWith: traits).pointSize
                try await wait {
                    window.layoutIfNeeded()
                    return labels().allSatisfy { label in
                        let expected = label.accessibilityIdentifier == "value" ? expectedValue : expectedCaption
                        return abs(label.bounds.width - width) < 0.5 && abs(label.font.pointSize - expected) < 0.01
                    }
                }
                for (index,label) in labels().enumerated() {
                    XCTAssertTrue(label === original[index],"Environment changes update the real native leaf in place")
                    XCTAssertEqual(label.traitCollection.preferredContentSizeCategory,.large)
                    XCTAssertTrue(label.isAccessibilityElement); XCTAssertFalse(label.accessibilityElementsHidden)
                    XCTAssertFalse(label.isHidden); XCTAssertEqual(label.alpha,1)
                    // UILabel derives its AX label from text through UIKit's
                    // accessibility system; the raw override may be nil.
                    XCTAssertNotNil(label.text)
                    XCTAssertFalse(label.text?.isEmpty ?? true)
                    XCTAssertFalse(label.adjustsFontSizeToFitWidth)
                    XCTAssertEqual(label.lineBreakMode,label.numberOfLines == 0 ? .byWordWrapping : .byTruncatingTail)
                    XCTAssertFalse(label.adjustsFontForContentSizeCategory,"No second UIKit-trait font scaling")
                    XCTAssertGreaterThanOrEqual(label.bounds.height,ceil(label.font.lineHeight) + 4)
                    // The raw accessibilityFrame can be zero in a hosted
                    // UIView even when system AX exposes its actual geometry.
                    // Check the mounted view geometry here; the chooser UI
                    // audit independently checks the resolved AX leaf/frame.
                    let mountedFrame = label.convert(label.bounds,to: window)
                    XCTAssertGreaterThanOrEqual(mountedFrame.height,label.bounds.height - 0.5)
                    XCTAssertTrue(mountedFrame.minX.isFinite && mountedFrame.minY.isFinite && mountedFrame.width > 0,
                                  "The native label has finite mounted geometry")
                    assertCompleteGlyphLayout(label)
                }
                XCTAssertEqual(labels().first { $0.accessibilityIdentifier == "value" }?.numberOfLines,
                               size.isAccessibilitySize ? 0 : 2)
            }
        }
        state.value = "My Ångström fibre — reinforced filament 世界 · long custom preset with descenders gypqj"
        try await wait { labels().first { $0.accessibilityIdentifier == "value" }?.text == state.value }
        window.layoutIfNeeded()
        for label in labels() { assertCompleteGlyphLayout(label) }
    }

    private func assertCompleteGlyphLayout(_ label: UILabel, file: StaticString = #filePath, line: UInt = #line) {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byWordWrapping
        let storage = NSTextStorage(string: label.text ?? "",attributes: [.font: label.font as Any,.paragraphStyle: paragraph])
        let layout = NSLayoutManager(), container = NSTextContainer(size: CGSize(width: label.bounds.width,height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0; container.lineBreakMode = .byWordWrapping
        container.maximumNumberOfLines = label.numberOfLines
        layout.addTextContainer(container); storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(for: container)
        let characters = layout.characterRange(forGlyphRange: glyphs,actualGlyphRange: nil)
        XCTAssertEqual(characters.length,storage.length,"Every source character must remain in the laid-out text",file: file,line: line)
        let glyphBounds = layout.boundingRect(forGlyphRange: glyphs,in: container)
        XCTAssertLessThanOrEqual(glyphBounds.maxY,label.bounds.height - 4 + 0.01,
                                 "Actual font glyphs must fit the native drawing area",file: file,line: line)
        XCTAssertLessThanOrEqual(glyphBounds.maxX,label.bounds.width + 0.01,file: file,line: line)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while !condition(), ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(),"Hosted native profile text did not finish layout")
    }

    private final class TextState: ObservableObject {
        @Published var size = DynamicTypeSize.large
        @Published var width: CGFloat = 525.5
        @Published var value = "Choose a preset below"
    }
    private struct TextHost: View {
        @ObservedObject var state: TextState
        var body: some View {
            VStack(alignment: .leading,spacing: 2) {
                StudioProfileWrappingText("Filament 2 preset",style: .caption1,
                    color: StudioColor.uiColor(.textSecondary),identifier: "caption")
                StudioProfileWrappingText(state.value,style: .subheadline,weight: .semibold,
                    maximumLines: state.size.isAccessibilitySize ? 0 : 2,identifier: "value")
                StudioProfileWrappingText("96 compatible presets · Bambu Lab X1 Carbon 0.4 nozzle",style: .caption1,
                    color: StudioColor.uiColor(.textSecondary),identifier: "count")
            }
            .frame(width: state.width)
            .environment(\.dynamicTypeSize,state.size)
        }
    }
}
