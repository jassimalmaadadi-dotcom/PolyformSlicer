import XCTest
@testable import Studio

/// The Device board's words (owner's pick, 13 Nov 2026): the status block beside the hours says
/// what the printer is doing, which step it is in, and a problem when there is one.
final class StudioBoardPresentationTests: XCTestCase {
    typealias B = StudioBoardPresentation

    private func snapshot(_ fields: String) throws -> StudioPrinterSnapshot {
        let json = #"{"print":{"command":"push_status","msg":0,"printer_type":"O1C2", "# + fields + "}}"
        var reducer = StudioPrinterTelemetryReducer()
        return try XCTUnwrap(try reducer.consume(Data(json.utf8)))
    }
    private func status(_ snapshot: StudioPrinterSnapshot, stopped: Bool = false, error: String? = nil, notices: Int = 0,
                        rack: Bool = false, remembered: [String] = []) -> B.Status? {
        B.status(snapshot, stopped: stopped, error: error, noticeCount: notices, rackNeedsReview: rack, remembered: remembered)
    }

    func testNothingToSayWhenIdleAndWell() throws {
        for state in ["IDLE", "FINISH", "FAILED"] {
            XCTAssertNil(status(try snapshot(#""gcode_state":"# + "\"\(state)\"")), state)
        }
        let running = try snapshot(#""gcode_state":"RUNNING","layer_num":3,"total_layer_num":9"#)
        XCTAssertNil(status(running, stopped: true), "A print this app saw stop is not a running job")
    }

    func testIdleProblemsAreShortHeadlinesWithAnAction() throws {
        let idle = try snapshot(#""gcode_state":"IDLE""#)
        let error = try XCTUnwrap(status(idle, error: "The nozzle is clogged."))
        XCTAssertEqual(error.headline, "Attention"); XCTAssertEqual(error.detail, "The nozzle is clogged.")
        XCTAssertEqual(error.tone, .warning); XCTAssertTrue(error.hasAction)
        XCTAssertTrue(error.steps.isEmpty && error.facts.isEmpty, "Only its two lines when nothing is printing")
        XCTAssertEqual(status(idle, notices: 1)?.detail, "1 printer alert")
        XCTAssertEqual(status(idle, notices: 3)?.detail, "3 printer alerts")
        let rack = try XCTUnwrap(status(idle, rack: true))
        XCTAssertEqual(rack.headline, "Hotend rack"); XCTAssertEqual(rack.detail, "Needs review")
        XCTAssertEqual(status(idle, error: "E", notices: 2, rack: true)?.detail, "E", "The printer's error comes first")
    }

    func testGettingReadyShowsThePrintersOwnSteps() throws {
        let preparing = try snapshot(#""gcode_state":"PREPARE","layer_num":0,"total_layer_num":240,"stg":[13,1,7,8,39,0],"stg_cur":1"#)
        let shown = try XCTUnwrap(status(preparing))
        XCTAssertEqual(shown.headline, "Auto bed leveling")
        XCTAssertEqual(shown.detail, "Step 2 of 6 before the print")
        XCTAssertEqual(shown.tone, .normal); XCTAssertFalse(shown.hasAction)
        XCTAssertEqual(shown.steps.map(\.name), ["Homing toolhead", "Auto bed leveling", "Heating nozzle", "Calibrating dynamic flow",
                                                 "Nozzle offset calibration", "Printing"])
        XCTAssertEqual(shown.steps.map(\.status), [.done, .current, .upcoming, .upcoming, .upcoming, .upcoming])
        XCTAssertTrue(shown.facts.isEmpty)
        XCTAssertEqual(B.stepNames(preparing), ["Homing toolhead", "Auto bed leveling", "Heating nozzle", "Calibrating dynamic flow",
                                                "Nozzle offset calibration"], "Remembered without Printing itself")
    }

    func testPrintingKeepsTheStepsItSawOrShowsWhatItKnows() throws {
        let printing = try snapshot(#""gcode_state":"RUNNING","layer_num":84,"total_layer_num":200,"stg":[],"stg_cur":0"#)
        let plain = try XCTUnwrap(status(printing))
        XCTAssertEqual(plain.headline, "Printing")
        XCTAssertTrue(plain.steps.isEmpty)
        XCTAssertTrue(plain.facts.isEmpty, "Nothing the tile already says elsewhere (layer, nozzle, filament, speed) is repeated")
        let seen = try XCTUnwrap(status(printing, remembered: ["Homing toolhead", "Auto bed leveling"]))
        XCTAssertEqual(seen.steps.map(\.name), ["Homing toolhead", "Auto bed leveling", "Printing"])
        XCTAssertEqual(seen.steps.map(\.status), [.done, .done, .current])
        XCTAssertTrue(seen.facts.isEmpty)
    }

    func testAPauseOrAnErrorTurnsTheBlockIntoAWarning() throws {
        let paused = try snapshot(#""gcode_state":"PAUSE","layer_num":84,"total_layer_num":200,"stg":[0],"stg_cur":6"#)
        let shown = try XCTUnwrap(status(paused))
        XCTAssertEqual(shown.headline, "Paused"); XCTAssertEqual(shown.tone, .warning)
        XCTAssertFalse(shown.hasAction, "A pause with nothing to read has no What to do")
        let withError = try XCTUnwrap(status(paused, error: "Filament ran out."))
        XCTAssertEqual(withError.detail, "Filament ran out."); XCTAssertTrue(withError.hasAction)
        let printing = try snapshot(#""gcode_state":"RUNNING","layer_num":84,"total_layer_num":200"#)
        let alert = try XCTUnwrap(status(printing, notices: 2))
        XCTAssertEqual(alert.headline, "Printing"); XCTAssertEqual(alert.detail, "2 printer alerts")
        XCTAssertEqual(alert.tone, .normal); XCTAssertTrue(alert.hasAction)
        let pausedSeen = try XCTUnwrap(status(paused, remembered: ["Homing toolhead"]))
        XCTAssertEqual(pausedSeen.steps.last, .init(name: "Printing", status: .current, paused: true))
    }

    func testPauseReasonIsTheWordsInBrackets() {
        XCTAssertEqual(B.pauseReason("Paused (filament ran out)"), "Filament ran out")
        XCTAssertEqual(B.pauseReason("Pause (nozzle clog)"), "Nozzle clog")
        XCTAssertNil(B.pauseReason("Paused by the user"))
        XCTAssertNil(B.pauseReason("Pause ()"))
    }

    func testTheWindowKeepsTheCurrentStepInView() {
        let steps = (0..<10).map { B.Step(name: "S\($0)", status: $0 < 7 ? .done : ($0 == 7 ? .current : .upcoming)) }
        let shown = B.window(steps)
        XCTAssertEqual(shown.count, B.visibleRows)
        XCTAssertTrue(shown.contains { $0.status == .current })
        XCTAssertEqual(shown.map(\.name), ["S4", "S5", "S6", "S7", "S8", "S9"])
        XCTAssertEqual(B.window(Array(steps.prefix(4))).count, 4, "A short list is left alone")
        let early = (0..<10).map { B.Step(name: "S\($0)", status: $0 == 0 ? .current : .upcoming) }
        XCTAssertEqual(B.window(early).first?.name, "S0")
    }

    func testTimeAndLayerLines() throws {
        XCTAssertNil(B.timeParts(nil)); XCTAssertNil(B.timeParts(-1)); XCTAssertNil(B.timeParts(.infinity))
        let short = try XCTUnwrap(B.timeParts(39)); XCTAssertEqual(short.hours, 0); XCTAssertEqual(short.minutes, 39)
        let long = try XCTUnwrap(B.timeParts(86)); XCTAssertEqual(long.hours, 1); XCTAssertEqual(long.minutes, 26)
        XCTAssertEqual(B.layerLine(try snapshot(#""gcode_state":"RUNNING","layer_num":84,"total_layer_num":200"#)), "Layer 84 of 200")
        XCTAssertEqual(B.layerLine(try snapshot(#""gcode_state":"PREPARE","layer_num":0,"total_layer_num":240"#)), "240 layers")
        XCTAssertNil(B.layerLine(try snapshot(#""gcode_state":"RUNNING""#)))
    }

    func testFlowIsShortAndUnknownIsLeftBlank() {
        XCTAssertEqual(B.flowShort("Standard"), "Std"); XCTAssertEqual(B.flowShort("High Flow"), "HF")
        XCTAssertEqual(B.flowShort("TPU High Flow"), "TPU"); XCTAssertEqual(B.flowShort(nil), ""); XCTAssertEqual(B.flowShort("Future"), "")
        let slot = B.HotendSlot(id: "a", label: "3", size: "0.4", flow: "Std", onToolhead: false)
        XCTAssertEqual(slot.spoken, "Rack slot 3, 0.4 millimeters, Std")
        XCTAssertEqual(B.HotendSlot(id: "b", label: "R", size: "–", flow: "", onToolhead: true).spoken, "Right nozzle, size not reported")
    }
}
