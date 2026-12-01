import XCTest
@testable import Studio

final class StudioDesktopSettingIndexTests: XCTestCase {
    func testPhysicalNozzleIndicesDoNotUseVariantCardinality() {
        let values = ["nozzle_diameter": "0.4,0.6", "printer_extruder_id": "1,1,2",
                      "min_layer_height": "0.08,0.12"]
        XCTAssertEqual(resolve("min_layer_height", "extruder_idx", extruder: 0, values: values), .element(0))
        XCTAssertEqual(resolve("min_layer_height", "extruder_idx", extruder: 1, values: values), .element(1))
        assertUnsupported(resolve("min_layer_height", "extruder_idx", extruder: 2, values: values))
        assertUnsupported(resolve("min_layer_height", "extruder_idx", extruder: nil, values: values))
    }

    func testCompactPrinterVariantsResolveEachPhysicalExtruder() {
        let values = ["nozzle_diameter": "0.4,0.4", "printer_extruder_id": "1,2", "retraction_length": "0.8,1.2"]
        XCTAssertEqual(resolve("retraction_length", "extruder_idx", extruder: 0, values: values), .element(0))
        XCTAssertEqual(resolve("retraction_length", "extruder_idx", extruder: 1, values: values), .element(1))
        XCTAssertEqual(resolve("retraction_length", "extruder_idx", extruder: 0,
                               values: ["nozzle_diameter": "0.4", "printer_extruder_id": "1", "retraction_length": "0.8"]), .element(0))
    }

    func testAmbiguousOrReorderedVariantsNeverFallBackToPageIndex() {
        for ids in ["1,1,1,2,2", "1,1,2", "2,1", "1,1", "1", "1,,2", "1,x", ""] {
            let values = ["nozzle_diameter": "0.4,0.4", "printer_extruder_id": ids, "retraction_length": "0.8,1.2"]
            assertUnsupported(resolve("retraction_length", "extruder_idx", extruder: 1, values: values))
        }
        assertUnsupported(resolve("retraction_length", "extruder_idx", extruder: 1,
                                  values: ["nozzle_diameter": "0.4,0.4", "retraction_length": "0.8,1.2"]))
    }

    func testMotionModesUseSelectedExtruderTimesTwoPlusMode() {
        let values = ["nozzle_diameter": "0.4,0.4", "printer_extruder_id": "1,2",
                      "machine_max_speed_x": "500,250,600,300"]
        XCTAssertEqual(resolve("machine_max_speed_x", "0", motion: 0, values: values), .element(0))
        XCTAssertEqual(resolve("machine_max_speed_x", "1", motion: 0, values: values), .element(1))
        XCTAssertEqual(resolve("machine_max_speed_x", "0", motion: 1, values: values), .element(2))
        XCTAssertEqual(resolve("machine_max_speed_x", "1", motion: 1, values: values), .element(3))
        assertUnsupported(resolve("machine_max_speed_x", "0", motion: nil, values: values))
        assertUnsupported(resolve("machine_max_speed_x", "0", motion: 2, values: values))
        assertUnsupported(resolve("machine_max_speed_x", "2", motion: 0, values: values))
        assertUnsupported(resolve("machine_max_speed_x", "extruder_idx", motion: 0, values: values))
    }

    func testEveryIndexedShapeMustHaveExactNonemptyCardinality() {
        for raw in ["0.8", "0.8,1.2,1.6", "0.8,", ",1.2", "0.8, ", ""] {
            let values = ["nozzle_diameter": "0.4,0.4", "printer_extruder_id": "1,2", "retraction_length": raw]
            assertUnsupported(resolve("retraction_length", "extruder_idx", extruder: 0, values: values))
        }
        for raw in ["500,250", "500,250,600", "500,250,600,", "500,,600,300", "500,250,600,300,100"] {
            let values = ["nozzle_diameter": "0.4,0.4", "printer_extruder_id": "1,2", "machine_max_speed_x": raw]
            assertUnsupported(resolve("machine_max_speed_x", "0", motion: 0, values: values))
        }
        assertUnsupported(resolve("min_layer_height", "extruder_idx", extruder: 0,
                                  values: ["nozzle_diameter": "0.4,", "min_layer_height": "0.08,0.08"]))
    }

    func testProcessSourceSlotZeroFollowsSelectedCompactProcessExtruder() {
        let values = ["nozzle_diameter": "0.4,0.4", "print_extruder_id": "1,2", "outer_wall_speed": "200,220"]
        XCTAssertEqual(resolve("outer_wall_speed", "0", process: 0, values: values), .element(0))
        XCTAssertEqual(resolve("outer_wall_speed", "0", process: 1, values: values), .element(1))
        assertUnsupported(resolve("outer_wall_speed", "0", process: 2, values: values))
        assertUnsupported(resolve("outer_wall_speed", "1", process: 0, values: values))
        for ids in ["1,1,2", "2,1", "1"] {
            var ambiguous = values
            ambiguous["print_extruder_id"] = ids
            assertUnsupported(resolve("outer_wall_speed", "0", process: 1, values: ambiguous))
        }
        var wrongShape = values
        wrongShape["outer_wall_speed"] = "200"
        assertUnsupported(resolve("outer_wall_speed", "0", process: 0, values: wrongShape))
    }

    func testUnindexedRowsStayWholeAndUnknownIndicesDoNotInventVariantSelection() {
        XCTAssertEqual(resolve("extruder_offset", nil, extruder: 1, values: [:]), .wholeValue)
        XCTAssertEqual(resolve("retraction_length", nil, values: [:]), .wholeValue)
        assertUnsupported(resolve("outer_wall_speed", "0", values: ["outer_wall_speed": "200,220"]))
        assertUnsupported(resolve("unknown", "0", values: ["unknown": "1,2"]))
        XCTAssertFalse(StudioDesktopSettingIndex.motionVariantKeys.contains("machine_max_force_Y"),
                       "Scalar motion values do not have Normal/Silent vector indices.")
        XCTAssertFalse(StudioDesktopSettingIndex.printerVariantKeys.contains("min_layer_height"))
        XCTAssertTrue(StudioDesktopSettingIndex.physicalExtruderKeys.contains("min_layer_height"))
    }

    private func resolve(_ key: String, _ sourceIndex: String?, extruder: Int? = nil, motion: Int? = nil, process: Int = 0,
                         values: [String: String]) -> StudioDesktopSettingIndex.Resolution {
        StudioDesktopSettingIndex.resolve(key: key, sourceIndex: sourceIndex, extruderIndex: extruder,
                                          motionExtruderIndex: motion, processExtruderIndex: process, values: values)
    }

    private func assertUnsupported(_ result: StudioDesktopSettingIndex.Resolution,
                                   file: StaticString = #filePath, line: UInt = #line) {
        guard case .unsupported(let reason) = result else {
            return XCTFail("An unresolved mapping must not select a cell: \(result)", file: file, line: line)
        }
        XCTAssertFalse(reason.isEmpty, file: file, line: line)
    }
}
