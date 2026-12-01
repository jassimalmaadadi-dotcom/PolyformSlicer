import XCTest
@testable import Studio

final class StudioToolReachabilityTests: XCTestCase {
    // BambuStudio H2C 0.4 profile + fdm_bbl_3dp_002_common, verified
    // 2026-11-08. These are test fixtures; production uses effective settings.
    private let settings = [
        "nozzle_diameter": "0.4,0.4", "printable_area": "0x0,330x0,330x320,0x320",
        "printable_height": "325", "extruder_printable_height": "320,325",
        "extruder_printable_area": "0x0,325x0,325x320,0x320#25x0,330x0,330x320,25x320"
    ]

    private func reach(_ tools: Set<Int>) throws -> StudioToolReachability {
        StudioToolReachability(profile: try XCTUnwrap(.init(settings: settings)), usage: .known(tools), scope: "Selection")
    }

    func testRightNozzleLeavesLeft25MillimetresUnavailable() throws {
        let value = try reach([1])
        XCTAssertEqual(value.sharedArea?.min, SIMD2(25, 0))
        XCTAssertEqual(value.sharedArea?.max, SIMD2(330, 320))
        XCTAssertEqual(value.excludedAreas, [.init(min: .zero, max: SIMD2(25, 320))])
    }

    func testLeftNozzleLeavesRight5MillimetresUnavailable() throws {
        let value = try reach([0])
        XCTAssertEqual(value.sharedArea?.max, SIMD2(325, 320))
        XCTAssertEqual(value.excludedAreas, [.init(min: SIMD2(325, 0), max: SIMD2(330, 320))])
        XCTAssertEqual(value.profile.heights, [320, 325])
    }

    func testBothNozzlesUseTheirIntersection() throws {
        let value = try reach([0, 1])
        XCTAssertEqual(value.sharedArea, .init(min: SIMD2(25, 0), max: SIMD2(325, 320)))
        XCTAssertEqual(value.excludedAreas.count, 2)
        XCTAssertTrue(value.summary.contains("both"))
    }

    func testBoundaryIsInclusiveAndNonfinitePointFails() throws {
        let area = try XCTUnwrap(reach([1]).sharedArea)
        XCTAssertTrue(area.contains(SIMD2(25, 0)))
        XCTAssertTrue(area.contains(SIMD2(330, 320)))
        XCTAssertFalse(area.contains(SIMD2(24.999, 20)))
        XCTAssertFalse(area.contains(SIMD2(330.001, 20)))
        XCTAssertFalse(area.contains(SIMD2(.nan, 20)))
    }

    func testMissingInvalidAndAutomaticMappingRemainUnresolved() {
        for map in [[], [1], [1, 0], [1, -1], [1, 3]] {
            XCTAssertEqual(StudioToolReachability.Usage.resolve(materials: [2], filamentMap: map,
                toolCount: 2, automatic: false), .unresolved)
        }
        XCTAssertEqual(StudioToolReachability.Usage.resolve(materials: [2], filamentMap: [1, 2],
            toolCount: 2, automatic: true), .unresolved)
        XCTAssertEqual(StudioToolReachability.Usage.resolve(materials: [1, 2], filamentMap: [1, 2],
            toolCount: 2, automatic: false), .known([0, 1]))
    }

    func testUnresolvedUsageShowsLimitsWithoutSafeAreaClaim() throws {
        let profile = try XCTUnwrap(StudioToolReachability.Profile(settings: settings))
        let value = StudioToolReachability(profile: profile, usage: .unresolved, scope: "Plate 1")
        XCTAssertNil(value.sharedArea)
        XCTAssertEqual(value.excludedAreas, [])
        XCTAssertEqual(value.tools, [0, 1])
        // With the nozzles assigned automatically the plate says where each one cannot go (13 Nov 2026),
        // and still names no area as safe for the whole print.
        XCTAssertEqual(value.summary, "Left 25 mm: left nozzle only · Right 5 mm: right nozzle only")
        XCTAssertFalse(value.summary.lowercased().contains("reach"), "No safe-area claim while the assignment is not known")
    }

    func testMalformedAreaCannotShiftRightToolToLeftIndex() {
        for invalid in ["#25x0,330x0,330x320,25x320", "bad#25x0,330x0,330x320,25x320",
                        "0x0,325x0,325x320,0x320#", "0x0,325x0,325x320,0x320"] {
            var config = settings; config["extruder_printable_area"] = invalid
            XCTAssertNil(StudioToolReachability.Profile(settings: config))
        }
    }

    func testNonrectangularAndMalformedPolygonsNeverBecomeBoundingBoxes() {
        for polygon in ["0x0,20x0,0x20", "0x0,20x20,20x0,0x20",
                        "0x0,20x0,20x10,10x20,0x20", "0x0,20x0,nanx20,0x20"] {
            XCTAssertNil(StudioToolReachability.Rect.parse(polygon))
        }
    }

    func testNegativeAndNonzeroOriginsRemainLocalGeometry() throws {
        let rect = try XCTUnwrap(StudioToolReachability.Rect.parse("-10x-20,20x-20,20x10,-10x10"))
        XCTAssertEqual(rect.min, SIMD2(-10, -20))
        XCTAssertTrue(rect.contains(SIMD2(-10, -20)))
        let shifted = try XCTUnwrap(StudioToolReachability.Rect.parse("10x20,40x20,40x50,10x50"))
        let strips = shifted.subtracting(.init(min: SIMD2(15, 25), max: SIMD2(30, 40)))
        XCTAssertEqual(strips.count, 4)
        XCTAssertEqual(strips.reduce(0.0) { $0 + ($1.max.x - $1.min.x) * ($1.max.y - $1.min.y) }, 675)
        // The UI adapter separately suppresses nonzero bed origins until its
        // grid/mesh convention is qualified; this test only checks geometry.
    }

    func testDisjointNozzlesHaveNoSharedAreaAndHatchWholeBed() throws {
        var config = settings
        config["extruder_printable_area"] = "0x0,100x0,100x320,0x320#200x0,330x0,330x320,200x320"
        let profile = try XCTUnwrap(StudioToolReachability.Profile(settings: config))
        let value = StudioToolReachability(profile: profile, usage: .known([0, 1]), scope: "Selection")
        XCTAssertNil(value.sharedArea)
        XCTAssertEqual(value.excludedAreas, [profile.bed])
    }
}
