import Foundation
import XCTest
@testable import Studio

final class StudioPrinterStageTests: XCTestCase {
    func testStageNamesFollowBambuTable() {
        XCTAssertEqual(StudioPrinterStage.name(0), "Printing")
        XCTAssertEqual(StudioPrinterStage.name(1), "Auto bed leveling")
        XCTAssertEqual(StudioPrinterStage.name(13), "Homing toolhead")
        XCTAssertEqual(StudioPrinterStage.name(39), "Nozzle offset calibration")
        XCTAssertEqual(StudioPrinterStage.name(40), "High-temperature auto bed leveling")
        XCTAssertEqual(StudioPrinterStage.name(77), "Preparing AMS")
        XCTAssertNil(StudioPrinterStage.name(78)); XCTAssertNil(StudioPrinterStage.name(-1))
    }

    func testPauseStages() {
        for code in [6, 16, 17, 26, 35] { XCTAssertTrue(StudioPrinterStage.isPause(code), "\(code)") }
        for code in [0, 1, 5, 22, 77, 255] { XCTAssertFalse(StudioPrinterStage.isPause(code), "\(code)") }
    }

    func testReportParsesStageFields() throws {
        var reducer = StudioPrinterTelemetryReducer()
        let snapshot = try XCTUnwrap(reducer.consume(Data(#"{"print":{"command":"push_status","msg":0,"gcode_state":"PREPARE","stg":[13,1,8,0],"stg_cur":1,"mc_print_stage":"2"}}"#.utf8)))
        XCTAssertEqual(snapshot.stage, 1); XCTAssertEqual(snapshot.stageList, [13, 1, 8, 0])
        XCTAssertEqual(snapshot.printStage, 2)
        for token in ["255", "-1"] {
            var idle = StudioPrinterTelemetryReducer()
            let wire = "{\"print\":{\"command\":\"push_status\",\"msg\":0,\"gcode_state\":\"IDLE\",\"stg\":[],\"stg_cur\":" + token + ",\"mc_print_stage\":1}}"
            let parsed = try XCTUnwrap(idle.consume(Data(wire.utf8)))
            XCTAssertNil(parsed.stage, token); XCTAssertEqual(parsed.stageList, []); XCTAssertEqual(parsed.printStage, 1)
        }
    }

    func testStageStepsMarkDoneCurrentAndUpcoming() {
        var snapshot = StudioPrinterSnapshot()
        snapshot.stageList = [13, 1, 8, 0]
        snapshot.stage = 1
        let steps = snapshot.stageSteps
        XCTAssertEqual(steps.map { $0.code }, [13, 1, 8, 0])
        XCTAssertEqual(steps.map { $0.status }, [.done, .current, .upcoming, .upcoming])
        XCTAssertEqual(steps.map { $0.name }, ["Homing toolhead", "Auto bed leveling", "Calibrating dynamic flow", "Printing"])
        XCTAssertTrue(StudioPrinterSnapshot().stageSteps.isEmpty)
    }

    func testActivity() {
        var snapshot = StudioPrinterSnapshot()
        snapshot.state = "PREPARE"
        XCTAssertNil(snapshot.activity)
        snapshot.stage = 1
        XCTAssertNil(snapshot.activity, "Like Bambu, only while a stage plan (stg) is reported")
        snapshot.stageList = [1]
        XCTAssertEqual(snapshot.activity, "Auto bed leveling")
        snapshot.stage = 0; snapshot.state = "IDLE"
        XCTAssertNil(snapshot.activity, "Some firmware reports stg_cur 0 when idle.")
        snapshot.state = "RUNNING"
        XCTAssertEqual(snapshot.activity, "Printing")
    }

    func testSlotLabels() {
        func label(_ ams: String, _ tray: String) -> String {
            StudioPrinterSnapshot.slotLabel(StudioPrinterSlotReference(amsID: ams, trayID: tray))
        }
        XCTAssertEqual(label("0", "0"), "A1")
        XCTAssertEqual(label("1", "3"), "B4")
        XCTAssertEqual(label("128", "0"), "HT-A")
        XCTAssertEqual(label("129", "0"), "HT-B")
        XCTAssertEqual(label("255", "0"), "Ext")
        XCTAssertEqual(label("254", "0"), "Ext")
    }

    func testTrayForSlotFindsAMSAndExternalTrays() {
        func tray(_ id: String, ams: String?, material: String) -> StudioPrinterTray {
            StudioPrinterTray(id: id, amsID: ams, material: material, color: "FF0000FF", filamentID: nil,
                              presetID: nil, remainingPercent: nil, remainingGrams: nil)
        }
        func unit(_ id: String, _ trays: [StudioPrinterTray]) -> StudioPrinterAMS {
            StudioPrinterAMS(id: id, typeCode: 1, boundExtruderID: nil, rawInfo: nil, temperature: nil,
                             humidityPercent: nil, humidityLevel: nil, remainingDryMinutes: nil,
                             dryingState: nil, trays: trays, traysReported: true)
        }
        var snapshot = StudioPrinterSnapshot()
        snapshot.ams = [unit("0", [tray("0", ams: "0", material: "PLA"), tray("1", ams: "0", material: "PETG")]),
                        unit("1", [tray("2", ams: "1", material: "ABS")])]
        var external = tray("254", ams: nil, material: "TPU")
        external.externalPhysicalExtruderID = 1
        snapshot.externalSpools = [external]

        XCTAssertEqual(snapshot.tray(for: .init(amsID: "0", trayID: "1"))?.material, "PETG")
        XCTAssertEqual(snapshot.tray(for: .init(amsID: "1", trayID: "2"))?.material, "ABS")
        XCTAssertEqual(snapshot.tray(for: .init(amsID: "254", trayID: "0"))?.material, "TPU")
        XCTAssertNil(snapshot.tray(for: .init(amsID: "1", trayID: "0")))
        XCTAssertNil(snapshot.tray(for: .init(amsID: "3", trayID: "0")))
        XCTAssertNil(snapshot.tray(for: .init(amsID: "255", trayID: "0")))
    }
}
