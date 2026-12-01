import XCTest
@testable import Studio

final class StudioHotendFlushEstimateTests: XCTestCase {
    private let settings = ["nozzle_diameter": "0.4,0.4", "flush_volumes_matrix": "0,80,120,0,0,100,150,0",
                            "prime_volume_mode": "Default", "flush_multiplier": "1,0.5", "flush_multiplier_fast": "1,0.25"]
    func testSharedPhysicalNozzleHistoryUsesExactSequenceAndRightMatrix() throws {
        // Dedicated hotends never flush between these materials. Sharing the
        // right hotend makes 0->1 twice and 1->0 once: 350 mm3 * .5.
        let result = try XCTUnwrap(StudioHotendFlushEstimate.compare(sequence: [0,1,0,1], recommended: [16,17],
            selected: [16,16], filaments: 2, settings: settings, replacementTarget: nil))
        XCTAssertEqual(result.recommendedGrams, 0)
        XCTAssertEqual(result.selectedGrams, 175 * 1.26 * 0.001, accuracy: 0.000001)
    }
    func testReplacementAliasAndFastMultiplierMatchDesktop() throws {
        var fast = settings; fast["prime_volume_mode"] = "Fast"
        let result = try XCTUnwrap(StudioHotendFlushEstimate.compare(sequence: [0,1,0], recommended: [1,1],
            selected: [0,16], filaments: 2, settings: fast, replacementTarget: 16))
        XCTAssertEqual(result.recommendedGrams, 200 * 1.26 * 0.001, accuracy: 0.000001)
        XCTAssertEqual(result.selectedGrams, 250 * 0.25 * 1.26 * 0.001, accuracy: 0.000001)
        XCTAssertLessThan(result.differenceGrams, 0)
    }
    func testIncompleteOrMalformedInputsNeverBecomeAZeroEstimate() {
        for changed in [settings.merging(["flush_volumes_matrix": "0,100"]) { _, b in b },
                        settings.merging(["flush_multiplier": "nan,1"]) { _, b in b },
                        settings.merging(["prime_volume_mode": "unknown"]) { _, b in b }] {
            XCTAssertNil(StudioHotendFlushEstimate.compare(sequence: [0,1], recommended: [16,17], selected: [16,16],
                filaments: 2, settings: changed, replacementTarget: nil))
        }
        XCTAssertNil(StudioHotendFlushEstimate.compare(sequence: [0,2], recommended: [16,17], selected: [16,16],
            filaments: 2, settings: settings, replacementTarget: nil))
        XCTAssertNil(StudioHotendFlushEstimate.compare(sequence: [0,1], recommended: [16,-1], selected: [16,16],
            filaments: 2, settings: settings, replacementTarget: nil))
    }
}
