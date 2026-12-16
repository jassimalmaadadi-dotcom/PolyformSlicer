import XCTest
@testable import Studio

final class StudioFlushingVolumeTests: XCTestCase {
    func testLargeManualRequiresSameFreshPrinterAndHexBit41() {
        let session = UUID()
        let binding = StudioH2CObservationBinding(deviceKey: "verified", transportSessionID: session,
                                                  selectionGeneration: 1, connectionGeneration: 2)
        func capability(_ flags: String?, fresh: Bool = true, serial: String? = "verified",
                        model: String? = "P1S", current: UUID? = nil) -> StudioFlushCapability {
            .init(binding: binding, serial: serial, session: current ?? session, fresh: fresh,
                  prepared: "P1S", reported: model, fun2: flags)
        }
        let bit41 = "20000000000"
        let known = capability(bit41)
        XCTAssertTrue(known.allowsLargeManual(for: binding))
        var newSession = binding
        newSession.connectionGeneration += 1
        XCTAssertFalse(known.allowsLargeManual(for: newSession))
        XCTAssertFalse(known.allowsLargeManual(for: nil))
        XCTAssertNil(known.sendProblem(peak: 2000))
        XCTAssertNotNil(known.sendProblem(peak: 2001))
        for invalid in [capability("10000000000"), capability("0"), capability("0x20000000000"),
                        capability(nil), capability(bit41, fresh: false), capability(bit41, serial: "other"),
                        capability(bit41, model: "P2S"), capability(bit41, current: UUID())] {
            XCTAssertFalse(invalid.allowsLargeManual(for: binding))
            XCTAssertNotNil(invalid.sendProblem(peak: 1000.1))
            XCTAssertNil(invalid.sendProblem(peak: 1000))
        }
    }

    func testAutomaticAndManualLimitsUseEffectiveVolumeAndPreserveUneditedImports() throws {
        let input: [String: Any] = ["filaments": 2, "matrices": [[0.0, 1500.125, 345, 0], [0, 210, 280, 0]],
            "multipliers": [1, 2], "auto": [[0, 1000, 560, 0], [0, 880, 410, 0]],
            "max_volume": 900, "manual_max_volume": 2000]
        var matrix = try XCTUnwrap(StudioFlushMatrix(json: input))
        XCTAssertFalse(matrix.changed)
        matrix.normalise()
        XCTAssertEqual(matrix.matrices[0][1], 1500.125)
        matrix.matrices[1][2] = 1000
        XCTAssertNotNil(matrix.problem(largeManual: false))
        XCTAssertNil(matrix.problem(largeManual: true))
        matrix.normalise(largeManual: true)
        XCTAssertEqual(matrix.settingValues["flush_volumes_matrix"], "0,1500.125,345,0,0,210,1000,0")
        matrix.matrices[1][2] = 1001
        XCTAssertNotNil(matrix.problem(largeManual: true))
        matrix.autoCalculate(nozzle: 1)
        XCTAssertEqual(matrix.matrices[1], [0, 450, 410, 0])
        XCTAssertNil(matrix.problem(largeManual: false))
        matrix.multipliers[0] = 1.5
        XCTAssertNotNil(matrix.problem(largeManual: true))
        matrix.multipliers[0] = 1
        matrix.autoCalculate(nozzle: 0)
        XCTAssertEqual(matrix.matrices[0][1], 900)
        var legacy = input
        legacy.removeValue(forKey: "manual_max_volume")
        XCTAssertEqual(try XCTUnwrap(StudioFlushMatrix(json: legacy)).manualMaximum, 900)
    }

    func testReceiptBoundPeakIsOptionalAndMalformedPeaksAreRejected() throws {
        var value: [String: Any] = ["mode": "Auto For Flush", "checked_extrusion_moves": 420,
            "completed": [["material": 1, "nozzles": [["logical_extruder": 2, "volume_type": 0, "nozzle_group": 0]]]]]
        XCTAssertNil(try StudioCompletedRouting(value).peakFlushMM3)
        value["peak_flush_mm3"] = 1200.25
        XCTAssertEqual(try StudioCompletedRouting(value).peakFlushMM3, 1200.25)
        for invalid: Any in [true, -1.0, "900", Double.infinity] {
            value["peak_flush_mm3"] = invalid
            XCTAssertThrowsError(try StudioCompletedRouting(value))
        }
    }

    func testFastEditorWritesOnlyFastMultiplierAndCapsAutomaticEffectiveVolume() throws {
        var table = try XCTUnwrap(StudioFlushMatrix(json: [
            "filaments": 2, "matrices": [[0, 200, 300, 0]], "multipliers": [1.5],
            "multiplier_key": "flush_multiplier_fast", "auto": [[0, 900, 800, 0]], "manual_max_volume": 2000]))
        table.matrices[0][1] = 900
        XCTAssertNotNil(table.problem(largeManual: false))
        XCTAssertNil(table.problem(largeManual: true))
        XCTAssertEqual(table.settingValues["flush_multiplier_fast"], "1.5")
        XCTAssertNil(table.settingValues["flush_multiplier"])
        table.autoCalculate(nozzle: 0)
        XCTAssertEqual(table.matrices[0], [0, 600, 600, 0])
        XCTAssertNil(table.problem(largeManual: false))
    }

    func testFinalPhysicalAssignmentAndFastMultiplierGateLargeChangesOnly() throws {
        let session = UUID()
        let binding = StudioH2CObservationBinding(deviceKey: "p", transportSessionID: session,
                                                  selectionGeneration: 1, connectionGeneration: 2)
        func capability(_ flag: String, fresh: Bool = true) -> StudioFlushCapability {
            .init(binding: binding, serial: "p", session: session, fresh: fresh,
                  prepared: "H2C", reported: "H2C", fun2: flag)
        }
        let unknown = capability("20000000000", fresh: false)
        let unsupported = capability("0")
        let supported = capability("20000000000")
        var raw: [String: Any] = ["mode": "Auto For Flush", "checked_extrusion_moves": 420,
            "filament_sequence": [0, 1], "peak_flush_mm3": 0,
            "completed": [["material": 1, "nozzles": [["logical_extruder": 2, "volume_type": 0, "nozzle_group": 2]]],
                          ["material": 2, "nozzles": [["logical_extruder": 2, "volume_type": 0, "nozzle_group": 0]]]]]
        var review: [String: Any] = ["filaments": 2, "sides": 2, "effective_mm3": [0, 100, 100, 0, 0, 1350, 900, 0]]
        raw["flush_review"] = review
        func issue(_ printer: StudioFlushCapability, _ mapping: [Int]?, target: Int? = nil,
                   settings: [String: String] = [:]) throws -> String? {
            try printer.sendProblem(routing: StudioCompletedRouting(raw), usesMapping: mapping != nil, mapping: mapping,
                                    replacementTarget: target, legacySettings: settings, filaments: 2)
        }
        XCTAssertNil(try issue(unsupported, [16, 17]))
        XCTAssertNil(try issue(supported, [16, 16]))
        XCTAssertNotNil(try issue(unsupported, [16, 16]))
        XCTAssertNotNil(try issue(unsupported, [0, 16], target: 16))
        XCTAssertEqual(try issue(unknown, [16, 16]), StudioFlushCapability.needsRefresh)
        XCTAssertEqual(try issue(supported, [16]), StudioFlushCapability.unverified)
        raw["peak_flush_mm3"] = 1350
        XCTAssertNil(try issue(unsupported, [16, 17]))
        XCTAssertNotNil(try issue(unsupported, nil))
        raw["dynamic"] = true
        XCTAssertEqual(try issue(supported, [16, -1, 17]), StudioFlushCapability.unverified)
        review["groups"] = [2, 0]
        raw["flush_review"] = review
        XCTAssertNil(try issue(unsupported, [16, -1, 17]))
        XCTAssertNotNil(try issue(unsupported, [16, -1, 16]))
        raw.removeValue(forKey: "peak_flush_mm3")
        XCTAssertEqual(try issue(supported, nil), StudioFlushCapability.unverified)
        raw.removeValue(forKey: "flush_review")
        var settings = ["prime_volume_mode": "Fast", "flush_volumes_matrix": "0,100,100,0,0,900,900,0",
                        "flush_multiplier": "1,1", "flush_multiplier_fast": "1,1.5"]
        XCTAssertEqual(try issue(supported, [16, 16], settings: settings), StudioFlushCapability.unverified)
        XCTAssertEqual(try issue(unsupported, nil, settings: settings), StudioFlushCapability.unverified)
        settings["prime_volume_mode"] = "Default"
        XCTAssertNil(try issue(unknown, nil, settings: settings))
        XCTAssertNil(try issue(unknown, nil))
    }
}
