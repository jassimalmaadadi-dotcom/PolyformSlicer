import XCTest
@testable import Studio

/// The app's side of Bambu Studio's dependent-setting rules: reading the
/// core's answer and placing sub-settings under the row that controls them.
final class StudioSettingRulesTests: XCTestCase {
    private func rules(hidden: [String] = [], disabled: [String] = [], controls: [String: [String]] = [:],
                       available: Bool = true) -> StudioSettingRules {
        StudioSettingRules(["available": available, "hidden": hidden, "disabled": disabled, "controls": controls])
    }

    func testAnUnavailableAnswerHidesAndDisablesNothing() {
        let unavailable = rules(hidden: ["ironing_speed"], disabled: ["support_type"],
                                controls: ["enable_support": ["support_type"]], available: false)
        XCTAssertEqual(unavailable, .none)
        XCTAssertTrue(unavailable.hidden.isEmpty)
        XCTAssertTrue(unavailable.disabled.isEmpty)
        XCTAssertTrue(unavailable.parents.isEmpty)
        XCTAssertEqual(StudioSettingRules([:]), .none)
    }

    func testControlsAreReadAsEachSettingsParents() {
        let read = rules(hidden: ["ironing_speed"], disabled: ["support_type"],
                         controls: ["enable_support": ["support_type", "support_threshold_angle"],
                                    "support_type": ["support_threshold_angle"]])
        XCTAssertEqual(read.hidden, ["ironing_speed"])
        XCTAssertEqual(read.disabled, ["support_type"])
        XCTAssertEqual(read.parents["support_type"], ["enable_support"])
        XCTAssertEqual(read.parents["support_threshold_angle"], ["enable_support", "support_type"])
        XCTAssertNil(read.parents["enable_support"])
    }

    func testVersionFollowsTheRulesNotTheirOrder() {
        let first = rules(hidden: ["a", "b"], disabled: ["c"], controls: ["p": ["a", "b"]])
        let same = rules(hidden: ["b", "a"], disabled: ["c"], controls: ["p": ["b", "a"]])
        let different = rules(hidden: ["a"], disabled: ["c"], controls: ["p": ["a", "b"]])
        XCTAssertEqual(first, same)
        XCTAssertEqual(first.version, same.version)
        XCTAssertNotEqual(first.version, different.version)
        XCTAssertNotEqual(first.version, StudioSettingRules.none.version)
    }

    func testSubSettingsSitUnderAnEarlierRowOfTheSameGroup() {
        let support = rules(controls: ["enable_support": ["support_type", "support_style", "support_threshold_angle"],
                                       "support_type": ["support_threshold_angle"]])
        let levels = support.levels(rows: [("enable", ["enable_support"]), ("type", ["support_type"]), ("style", ["support_style"]),
                                           ("angle", ["support_threshold_angle"]), ("other", ["raft_layers"])])
        XCTAssertEqual(levels, ["type": 1, "style": 1, "angle": 2])
    }

    func testAControllerInAnotherGroupOrBelowDoesNotIndent() {
        // wall_loops controls seam_position on the desktop, but it is not a row of
        // the Seam group; and a row never sits under one that comes after it.
        let walls = rules(controls: ["wall_loops": ["seam_position"], "late_parent": ["early_child"]])
        XCTAssertTrue(walls.levels(rows: [("seam", ["seam_position"]), ("gap", ["seam_gap"])]).isEmpty)
        XCTAssertTrue(walls.levels(rows: [("child", ["early_child"]), ("parent", ["late_parent"])]).isEmpty)
    }

    func testNestingStopsAtTwoLevels() {
        let chain = rules(controls: ["a": ["b"], "b": ["c"], "c": ["d"]])
        XCTAssertEqual(chain.levels(rows: [("a", ["a"]), ("b", ["b"]), ("c", ["c"]), ("d", ["d"])]), ["b": 1, "c": 2, "d": 2])
    }
}
