import XCTest
@testable import Studio

/// Owner's project, 13 Nov 2026: a panel 4 mm inside the right nozzle's reach whose brim crossed
/// into the strip only the left nozzle reaches. The engine's sentence said neither what crossed
/// nor what to do; the plate did not show the strip.
final class StudioNozzleReachTests: XCTestCase {
    typealias F = StudioNozzleReachFailure
    typealias A = StudioNozzleReachAdvice

    /// The H2C's own numbers (Bambu Lab H2C 0.4 nozzle.json).
    private func h2c() throws -> StudioToolReachability.Profile {
        try XCTUnwrap(StudioToolReachability.Profile(settings: [
            "printable_area": "0x0,330x0,330x320,0x320", "nozzle_diameter": "0.4,0.4",
            "extruder_printable_area": "0x0,325x0,325x320,0x320#25x0,330x0,330x320,25x320"]))
    }
    private func failure(_ items: [F.Item]) -> F { F(plate: 1, message: "engine sentence", items: items) }
    private func item(extruder: Int, x: ClosedRange<Double>, y: ClosedRange<Double> = 47.5...196.3,
                      object: String? = nil, name: String? = nil) -> F.Item {
        F.Item(extruder: extruder, filament: 1, objectID: object, instanceID: object.map { $0 + "-i" }, name: name,
               min: SIMD2(x.lowerBound, y.lowerBound), max: SIMD2(x.upperBound, y.upperBound))
    }

    func testTheOwnersCaseSaysWhatCrossedAndOffersTheMove() throws {
        // The engine's own box for that slice: the brim reached 19.44 mm from the left edge.
        let advice = try XCTUnwrap(A.make(failure([item(extruder: 2, x: 19.437...287.184)]), profile: try h2c()))
        XCTAssertEqual(advice.text, "The right nozzle can't print in the left 25 mm of the plate. "
            + "What is printed here with filament 1 (a raft, brim and supports count) reaches 5.6 mm into it.")
        XCTAssertEqual(advice.shift, SIMD2(7, 0), "5.6 mm over plus a millimetre of clearance, rounded up")
        XCTAssertEqual(advice.button, "Move 7 mm right")
        XCTAssertNil(advice.targets, "A brim belongs to no single part: every part on the plate moves")
    }

    func testANamedPartMovesAloneAndTheLeftNozzlesStripIsOnTheRight() throws {
        let advice = try XCTUnwrap(A.make(failure([item(extruder: 1, x: 80...327, object: "o7", name: "Lid")]), profile: try h2c()))
        XCTAssertEqual(advice.text, "The left nozzle can't print in the right 5 mm of the plate. "
            + "\u{201C}Lid\u{201D}, with its raft, brim and supports, reaches 2 mm into it.")
        XCTAssertEqual(advice.shift, SIMD2(-3, 0)); XCTAssertEqual(advice.button, "Move 3 mm left")
        XCTAssertEqual(advice.targets, [A.Target(objectID: "o7", instanceID: "o7-i")])
    }

    func testNoMoveIsOfferedWhenItCannotClear() throws {
        // Wider than the right nozzle's whole reach: any move pushes it over the other side.
        let wide = try XCTUnwrap(A.make(failure([item(extruder: 2, x: 10...320)]), profile: try h2c()))
        XCTAssertNil(wide.shift); XCTAssertNil(wide.button)
        XCTAssertTrue(wide.text.hasSuffix("There is no room to move it clear on this plate: print it from the other nozzle, or turn it."))
        // Two refusals that need opposite moves.
        let both = try XCTUnwrap(A.make(failure([item(extruder: 2, x: 20...100), item(extruder: 1, x: 200...328)]), profile: try h2c()))
        XCTAssertNil(both.shift)
        XCTAssertTrue(both.text.contains("right nozzle")); XCTAssertTrue(both.text.contains("left nozzle"))
    }

    func testARefusalThatIsNotAboutAStripKeepsTheEnginesSentence() throws {
        XCTAssertNil(A.make(failure([item(extruder: 2, x: 40...300)]), profile: try h2c()), "Inside its nozzle's reach")
        XCTAssertNil(A.make(failure([item(extruder: 5, x: 0...10)]), profile: try h2c()), "A nozzle this printer does not have")
        // Over the plate's own edge, where no strip is: not this advice's business.
        XCTAssertNil(A.make(failure([item(extruder: 1, x: 30...300, y: -4...100)]), profile: try h2c()))
    }

    func testTheReplyIsReadStrictly() {
        let reach: [[String: Any]] = [["extruder": 2, "filament": 1, "object_label": -1, "min": [19.4, 47.5], "max": [287.2, 196.3]],
                                      ["extruder": 1, "filament": 2, "object_id": "25", "instance_id": "28", "name": "Imported_90",
                                       "min": [300.0, 10.0], "max": [327.0, 90.0]],
                                      ["extruder": 0, "filament": 1, "min": [0.0, 0.0], "max": [1.0, 1.0]],           // no such nozzle
                                      ["extruder": 2, "filament": 1, "min": [5.0, 0.0], "max": [1.0, 1.0]],           // inside out
                                      ["extruder": 2, "filament": 1, "min": [5.0], "max": [1.0, 1.0]]]                // malformed
        let read = F(plate: 1, message: "m", reply: ["success": false, "report": ["gcode_check": ["error_code": 1, "reach": reach]]])
        XCTAssertEqual(read?.items.count, 2)
        XCTAssertEqual(read?.items.first, F.Item(extruder: 2, filament: 1, objectID: nil, instanceID: nil, name: nil,
                                                  min: SIMD2(19.4, 47.5), max: SIMD2(287.2, 196.3)))
        XCTAssertEqual(read?.items.last?.name, "Imported_90"); XCTAssertEqual(read?.items.last?.objectID, "25")
        XCTAssertNil(F(plate: 1, message: "m", reply: ["success": false, "error": "x"]), "No report, nothing to add")
        XCTAssertNil(F(plate: 1, message: "m", reply: ["report": ["gcode_check": ["reach": [[String: Any]]()]]]))
    }

    func testThePlateNamesEachNozzlesStripWhenTheAssignmentIsAutomatic() throws {
        let reach = StudioToolReachability(profile: try h2c(), usage: .unresolved, scope: "Plate 2")
        XCTAssertEqual(reach.stripSummary, "Left 25 mm: left nozzle only · Right 5 mm: right nozzle only")
        XCTAssertEqual(reach.summary, "Left 25 mm: left nozzle only · Right 5 mm: right nozzle only",
                       "No \u{201C}assignment not verified\u{201D}: where each nozzle cannot go, in plain words")
        XCTAssertEqual(reach.strips.count, 2)
        XCTAssertTrue(reach.excludedAreas.isEmpty, "Nothing is ruled out for a filament until its nozzle is known")
        let known = StudioToolReachability(profile: try h2c(), usage: .known([1]), scope: "Plate 2")
        XCTAssertEqual(known.summary, "Right nozzle reach · Plate 2")
        XCTAssertEqual(known.excludedAreas.count, 1)
    }

    func testNozzleNames() {
        XCTAssertEqual(A.nozzleName(1, count: 2), "left nozzle"); XCTAssertEqual(A.nozzleName(2, count: 2), "right nozzle")
        XCTAssertEqual(A.nozzleName(3, count: 4), "nozzle 3"); XCTAssertEqual(A.nozzleName(1, count: 1), "nozzle")
    }
}
