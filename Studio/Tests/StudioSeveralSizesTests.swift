import XCTest
@testable import Studio

/// Several nozzle sizes on one plate (Bambu Studio 2.9.1, H3C "Multi-diameter mode").
final class StudioSeveralSizesTests: XCTestCase {
    private func h3c(_ runs: [StudioNozzleCount], sizes: [String]) -> ProfileSelection {
        var selection = ProfileSelection()
        selection.printer = "Bambu Lab H3C 0.4 nozzle"; selection.process = "0.20mm Standard @BBL H3C"
        selection.filaments = Array(repeating: "Bambu PLA Basic @BBL H3C", count: sizes.count)
        selection.filamentMap = sizes.map { _ in 1 }; selection.filamentVolumeMap = sizes.map { _ in 0 }
        selection.nozzleVolumeTypes = [Set(runs.map(\.volumeType)).count > 1 ? 2 : runs[0].volumeType]
        selection.nozzleConfiguration = [runs]
        selection.severalSizes = true; selection.filamentNozzleSizes = sizes
        return selection
    }

    func testTheRequestCarriesTheModeEachHotendsSizeAndEachFilamentsSize() throws {
        var selection = h3c([StudioNozzleCount(volumeType: 0, count: 6, diameter: "0.4"), StudioNozzleCount(volumeType: 0, count: 2, diameter: "0.2"),
                             StudioNozzleCount(volumeType: 4, count: 1, diameter: "0.4")], sizes: ["0.4", "0.2"])
        let value = selection.commandValue
        XCTAssertEqual(value["multi_nozzle_diameter_mode"] as? Bool, true)
        XCTAssertEqual(value["filament_nozzle_diameters"] as? [String], ["0.4", "0.2"])
        let runs = try XCTUnwrap((value["nozzle_configuration"] as? [[[String: Any]]])?.first)
        XCTAssertEqual(runs.map { $0["diameter"] as? String }, ["0.4", "0.2", "0.4"])
        XCTAssertEqual(runs.map { $0["count"] as? Int }, [6, 2, 1])
        XCTAssertEqual(selection.hotendSizes, ["0.2", "0.4"])
        // A filament added without a size takes the one before it.
        selection.filaments.append(selection.filaments[0])
        XCTAssertEqual(selection.alignedNozzleSizes, ["0.4", "0.2", "0.2"])
        // One size: no mode, no sizes.
        let one = StudioProfileChoice.oneSize(selection)
        XCTAssertNil(one.commandValue["multi_nozzle_diameter_mode"])
        XCTAssertNil(one.commandValue["filament_nozzle_diameters"])
        XCTAssertEqual(one.nozzleConfiguration, [[StudioNozzleCount(volumeType: 0, count: 8), StudioNozzleCount(volumeType: 4, count: 1)]],
                       "Hotends keep their flows, counted per flow")
        XCTAssertFalse(one.hasSameProfileInputs(as: selection))
    }

    func testAProjectSavedWithSeveralSizesIsReadBackHotendByHotend() throws {
        var selection = ProfileSelection()
        selection.filaments = ["Bambu PLA Basic @BBL H3C", "Bambu PLA Basic @BBL H3C 0.2 nozzle"]
        try selection.readMappings(from: [
            "filament_map": "1,1", "filament_volume_map": "0,0", "filament_map_mode": "Auto For Flush", "filament_nozzle_map": "1",
            "nozzle_volume_type": "Hybrid", "extruder_nozzle_stats": "Standard#8|TPU285#1", "extruder_max_nozzle_count": "9",
            "multi_nozzle_diameter_mode": "1", "filament_diameter_map": "0.4;0.2",
            "extruder_nozzle_count": "9", "extruder_nozzle_diameter": "0.4,0.4,0.4,0.4,0.4,0.2,0.2,0.4,0.6",
            "extruder_nozzle_volume_type": "Standard,Standard,Standard,Standard,Standard,Standard,Standard,TPU285,Standard",
        ])
        XCTAssertTrue(selection.severalSizes)
        XCTAssertEqual(selection.filamentNozzleSizes, ["0.4", "0.2"])
        XCTAssertEqual(selection.nozzleConfiguration, [[
            StudioNozzleCount(volumeType: 0, count: 5, diameter: "0.4"), StudioNozzleCount(volumeType: 0, count: 2, diameter: "0.2"),
            StudioNozzleCount(volumeType: 4, count: 1, diameter: "0.4"), StudioNozzleCount(volumeType: 0, count: 1, diameter: "0.6"),
        ]])
        // The same project read as one size forgets the sizes.
        var one = selection
        try one.readMappings(from: ["filament_map": "1,1", "filament_volume_map": "0,0", "nozzle_volume_type": "Hybrid",
                                    "extruder_nozzle_stats": "Standard#8|TPU285#1"])
        XCTAssertFalse(one.severalSizes); XCTAssertEqual(one.filamentNozzleSizes, [])
        // Incomplete per-hotend data is refused, never guessed.
        var broken = ProfileSelection(); broken.filaments = ["A"]
        XCTAssertThrowsError(try broken.readMappings(from: ["filament_map": "1", "filament_volume_map": "0", "nozzle_volume_type": "Standard",
            "multi_nozzle_diameter_mode": "1", "filament_diameter_map": "0.4", "extruder_nozzle_count": "9",
            "extruder_nozzle_diameter": "0.4,0.2", "extruder_nozzle_volume_type": "Standard,Standard"]))
    }

    func testAFilamentsSizeMustStayOnAHotend() {
        let selection = h3c([StudioNozzleCount(volumeType: 0, count: 9, diameter: "0.4")], sizes: ["0.4", "0.2"])
        XCTAssertEqual(StudioModel.sizeIssue(selection), "Filament 2 prints with a 0.2 mm nozzle. Give it another size first.")
        XCTAssertNil(StudioModel.sizeIssue(h3c([StudioNozzleCount(volumeType: 0, count: 9, diameter: "0.4")], sizes: ["0.4"])))
        XCTAssertNil(StudioModel.sizeIssue(StudioProfileChoice.oneSize(selection)), "One size has nothing to check")
    }

    func testTheNozzleBoxShowsEachHotendsOwnSize() {
        let slots = StudioNozzleBoxPresentation.slots(runs: [[StudioNozzleCount(volumeType: 0, count: 2, diameter: "0.4"),
                                                               StudioNozzleCount(volumeType: 0, count: 1, diameter: "0.2"),
                                                               StudioNozzleCount(volumeType: 4, count: 1, diameter: "0.4")]], diameters: [0.4])
        XCTAssertEqual(slots.map(\.label), ["1", "2", "3", "4"])
        XCTAssertEqual(slots.map(\.diameter), ["0.4", "0.4", "0.2", "0.4"])
        XCTAssertEqual(slots.map(\.flow), ["Std", "Std", "Std", "TPU"])
        // Without sizes it is the printer's, as before.
        XCTAssertEqual(StudioNozzleBoxPresentation.slots(runs: [[StudioNozzleCount(volumeType: 0, count: 2)]], diameters: [0.6]).map(\.diameter), ["0.6", "0.6"])
    }

    func testThePrintersSizesAndTheMadePairsComeFromTheCatalog() throws {
        let support = try XCTUnwrap(StudioSeveralSizes(["sizes": ["0.8", "0.2", "0.4", "0.6"], "anchor": "0.4",
            "made": [["diameter": "0.2", "volume_type": 0], ["diameter": "0.4", "volume_type": 0], ["diameter": "0.4", "volume_type": 4]]]))
        XCTAssertEqual(support.sizes, ["0.2", "0.4", "0.6", "0.8"])
        XCTAssertEqual(support.flows(at: "0.4"), [0, 4]); XCTAssertEqual(support.flows(at: "0.2"), [0]); XCTAssertEqual(support.flows(at: "0.6"), [])
        XCTAssertNil(StudioSeveralSizes(nil)); XCTAssertNil(StudioSeveralSizes(["sizes": [String](), "anchor": "0.4"]))
        XCTAssertTrue(StudioSeveralSizesAuto.keys.contains("wall_loops")); XCTAssertEqual(StudioSeveralSizesAuto.keys.count, 16)
        XCTAssertEqual(ProfileSelection.sizeText("0.40"), "0.4"); XCTAssertEqual(ProfileSelection.sizeText(" 0.2"), "0.2")
    }
}
